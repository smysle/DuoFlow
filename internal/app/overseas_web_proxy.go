package app

import (
	"bufio"
	"context"
	"crypto/tls"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"sync/atomic"
	"time"

	"golang.org/x/net/proxy"

	"douyin/internal/netproxy"
)

// mygo binds a named session to one numeric HTTP endpoint for the process.
// Keep that endpoint stable even when the user changes proxy type or address.
type webProxy struct {
	endpoint string
	server   *http.Server
	upstream atomic.Pointer[webUpstream]
}

type webUpstream struct {
	url       *url.URL
	ctx       context.Context
	cancel    context.CancelFunc
	transport *http.Transport
}

func newWebProxy(u *url.URL) (*webProxy, error) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	p := &webProxy{endpoint: "http://" + ln.Addr().String()}
	p.server = &http.Server{Handler: p, ReadHeaderTimeout: 10 * time.Second, IdleTimeout: time.Minute}
	p.set(u)
	go p.server.Serve(ln)
	return p, nil
}

func (p *webProxy) set(u *url.URL) {
	var next *webUpstream
	if u != nil {
		ctx, cancel := context.WithCancel(context.Background())
		tr := netproxy.NewTransport(http.ProxyURL(u))
		tr.ForceAttemptHTTP2 = false // the upstream CONNECT exchange uses HTTP/1.1
		if u.Scheme == "https" {
			tr.TLSClientConfig = &tls.Config{ServerName: u.Hostname()}
		}
		next = &webUpstream{u, ctx, cancel, tr}
	}
	if old := p.upstream.Swap(next); old != nil {
		old.cancel() // includes hijacked CONNECT sockets, which Server.Close skips
		old.transport.CloseIdleConnections()
	}
}

func (p *webProxy) close() {
	p.set(nil)
	p.server.Close()
}

func (p *webProxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	up := p.upstream.Load()
	if up == nil {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	if r.Method == http.MethodConnect {
		// A client FIN cancels r.Context even when it still expects a reply.
		up.tunnel(w, r.Host)
		return
	}
	if r.URL.Scheme != "http" || r.URL.Host == "" {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	stop := context.AfterFunc(up.ctx, cancel)
	defer stop()
	// ReverseProxy removes hop-by-hop headers and streams the body unchanged.
	forward := httputil.ReverseProxy{Transport: up.transport, Rewrite: func(pr *httputil.ProxyRequest) {
		pr.Out.Header.Del("Proxy-Authorization")
		pr.Out.URL.RawQuery = pr.In.URL.RawQuery
	}}
	forward.ServeHTTP(w, r.WithContext(ctx))
}

func (up *webUpstream) tunnel(w http.ResponseWriter, target string) {
	if host, port, err := net.SplitHostPort(target); err != nil || host == "" || port == "" {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	remote, reader, err := up.connect(target)
	if err != nil {
		w.WriteHeader(http.StatusBadGateway)
		return
	}
	defer remote.Close()
	client, rw, err := http.NewResponseController(w).Hijack()
	if err != nil {
		return
	}
	defer client.Close()
	closeBoth := func() { client.Close(); remote.Close() }
	stop := context.AfterFunc(up.ctx, closeBoth)
	defer stop()
	idle := time.AfterFunc(tunnelIdle, closeBoth)
	defer idle.Stop()
	if _, err := io.WriteString(client, "HTTP/1.1 200 Connection Established\r\n\r\n"); err != nil {
		return
	}
	copyTo := func(dst net.Conn, src io.Reader) {
		if _, err := io.Copy(tunnelWriter{dst, idle}, src); err != nil {
			closeBoth()
		} else if c, ok := dst.(interface{ CloseWrite() error }); ok {
			c.CloseWrite()
		}
	}
	done := make(chan struct{})
	go func() {
		copyTo(remote, rw.Reader)
		close(done)
	}()
	copyTo(client, reader)
	<-done
}

const tunnelIdle = 2 * time.Minute

type tunnelWriter struct {
	conn net.Conn
	idle *time.Timer
}

func (w tunnelWriter) Write(b []byte) (int, error) {
	w.idle.Reset(tunnelIdle)
	return w.conn.Write(b)
}

// CONNECT carries the WebView's own TLS handshake. Dial only the upstream,
// leaving target DNS and the opaque stream to that proxy and the WebView.
func (up *webUpstream) connect(target string) (net.Conn, io.Reader, error) {
	ctx, cancel := context.WithTimeout(up.ctx, 20*time.Second)
	defer cancel()
	u := up.url
	port := u.Port()
	if port == "" {
		port = map[string]string{"http": "80", "https": "443", "socks5": "1080", "socks5h": "1080"}[u.Scheme]
	}
	addr := net.JoinHostPort(u.Hostname(), port)
	conn, err := up.transport.DialContext(ctx, "tcp", addr)
	if err != nil {
		return nil, nil, err
	}
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	if u.Scheme == "socks5" || u.Scheme == "socks5h" {
		// DialWithConn keeps TCP half-close available on the original socket.
		d, err := proxy.FromURL(u, nil)
		if err == nil {
			_, err = d.(interface {
				DialWithConn(context.Context, net.Conn, string, string) (net.Addr, error)
			}).DialWithConn(ctx, conn, "tcp", target)
		}
		if err != nil {
			conn.Close()
			return nil, nil, err
		}
		return conn, conn, nil
	}
	stream := conn
	if u.Scheme == "https" {
		stream = tls.Client(conn, up.transport.TLSClientConfig)
	}
	req := &http.Request{Method: http.MethodConnect, URL: &url.URL{Opaque: target}, Host: target, Header: make(http.Header)}
	if u.User != nil {
		password, _ := u.User.Password()
		basic := base64.StdEncoding.EncodeToString([]byte(u.User.Username() + ":" + password))
		req.Header.Set("Proxy-Authorization", "Basic "+basic)
	}
	if err := req.Write(stream); err != nil {
		conn.Close()
		return nil, nil, err
	}
	reader := bufio.NewReader(stream)
	resp, err := http.ReadResponse(reader, req)
	if err != nil || resp.StatusCode != http.StatusOK {
		conn.Close()
		if err == nil {
			err = fmt.Errorf("proxy CONNECT status %d", resp.StatusCode)
		}
		return nil, nil, err
	}
	return stream, reader, nil
}
