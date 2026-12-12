package bili

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestCollectedFoldersAndVideos(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		if r.URL.Path == "/x/frontend/finger/spi" {
			fmt.Fprint(w, `{"code":0,"data":{}}`)
			return
		}
		if r.Method != "GET" || q.Get("ps") != "20" || q.Get("platform") != "web" {
			t.Error("incorrect collection request")
		}
		var data string
		switch r.URL.Path + "/" + q.Get("pn") {
		case "/x/v3/fav/folder/collected/list/1":
			if q.Get("up_mid") != "77" {
				t.Error("wrong account")
			}
			data = `{"count":2,"list":[{"type":21,"id":"42","title":"合集","media_count":3,"cover":"//i0.hdslb.com/a.jpg","upper":{"mid":9,"name":"阿甲"}}]}`
		case "/x/v3/fav/folder/collected/list/2":
			data = `{"has_more":false,"list":[{"type":11,"id":42,"title":"订阅夹"}]}`
		case "/x/space/fav/season/list/1":
			if q.Get("season_id") != "42" || q.Get("mid") != "77" {
				t.Error("wrong season request")
			}
			data = `{"info":{"title":"合集","media_count":3},"medias":[{"id":1,"bvid":"BV1","title":"第一集","duration":9},{"id":2,"attr":9}]}`
		case "/x/space/fav/season/list/2":
			data = `{"info":{"media_count":3},"medias":[{"id":1,"bvid":"BV1"},{"id":3,"bv_id":"BV3","cid":33}]}`
		case "/x/v3/fav/resource/list/1":
			if q.Get("media_id") != "42" {
				t.Error("wrong subscription request")
			}
			data = `{"has_more":1,"medias":[{"id":5,"bvid":"BV5"}]}`
		case "/x/v3/fav/resource/list/2":
			data = `{"has_more":false,"medias":[{"id":6,"bvid":"BV6"}]}`
		default:
			t.Errorf("unexpected %s page %s", r.URL.Path, q.Get("pn"))
			http.NotFound(w, r)
			return
		}
		fmt.Fprintf(w, `{"code":0,"data":%s}`, data)
	}))
	defer srv.Close()
	c := New(Config{HTTPClient: srv.Client(), BaseURL: srv.URL})
	c.SetSession(Session{SESSDATA: "test", Account: Account{MID: 77}})
	fs, err := c.CollectedFolders(t.Context())
	if err != nil || len(fs) != 2 || !fs[0].Season || fs[0].Count != 3 || fs[0].Owner.Name != "阿甲" || fs[0].Cover != "https://i0.hdslb.com/a.jpg" || fs[1].Season {
		t.Fatalf("list: %+v %v", fs, err)
	}
	info, vs, err := c.CollectionVideos(t.Context(), fs[0])
	if err != nil || info.Title != "合集" || len(vs) != 2 || vs[0].BVID != "BV1" || vs[0].Duration != 9*time.Second || vs[1].CID != 33 || vs[1].BVID != "BV3" {
		t.Fatalf("season: %+v %+v %v", info, vs, err)
	}
	_, vs, err = c.CollectionVideos(t.Context(), fs[1])
	if err != nil || len(vs) != 2 || vs[0].BVID != "BV5" || vs[1].BVID != "BV6" {
		t.Fatalf("folder: %+v %v", vs, err)
	}
}
