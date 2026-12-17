package core

import (
	"bytes"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// 诊断应能定位失败的写操作，且不记录上游回显、查询参数或正文。
func TestRefusedWriteIsLoggedWithoutItsBody(t *testing.T) {
	var buf bytes.Buffer
	previous := log.Writer()
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(previous) })

	c := &Core{}
	refuse := c.handle(func(*http.Request) (any, error) {
		return nil, ErrNeedLogin("上游回显的登录信息")
	})
	mux := http.NewServeMux()
	mux.HandleFunc("POST /api/v1/douyin/comment", refuse)
	post := httptest.NewRequest(http.MethodPost, "/api/v1/douyin/comment?token=secret-token", strings.NewReader(`{"text":"私密评论正文"}`))
	mux.ServeHTTP(httptest.NewRecorder(), post)
	got := buf.String()
	if !strings.Contains(got, "POST /api/v1/douyin/comment") || !strings.Contains(got, "401 need_login") {
		t.Fatalf("refused POST not logged: %q", got)
	}
	if strings.Contains(got, "私密评论正文") || strings.Contains(got, "secret-token") || strings.Contains(got, "上游回显") {
		t.Fatalf("log leaked the request: %q", got)
	}

	buf.Reset()
	refuse(httptest.NewRecorder(), httptest.NewRequest(http.MethodGet, "/api/v1/douyin/auth", nil))
	if buf.Len() != 0 {
		t.Fatalf("a refused GET was logged: %q", buf.String())
	}
}
