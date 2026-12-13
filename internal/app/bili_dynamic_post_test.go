package app

import (
	"context"
	"fmt"
	"image/color"
	"sync/atomic"
	"testing"

	"github.com/egoist/mygo/ui"

	"douyin/internal/bili"
)

type biliPostService struct {
	*stubBiliService
	liked atomic.Bool
}

func (s *biliPostService) CommentsByType(_ context.Context, kind int, oid int64, offset string, sort int) (bili.CommentPage, error) {
	if kind == 17 {
		return bili.CommentPage{Items: []bili.Comment{{RPID: 8, Content: fmt.Sprintf("文字评论 %d", oid)}}}, nil
	}
	if kind != 11 || oid != 91 {
		return bili.CommentPage{}, fmt.Errorf("unexpected comment target %d/%d", kind, oid)
	}
	if offset == "page2" {
		return bili.CommentPage{Items: []bili.Comment{{RPID: 7, Author: "观众", Content: "第二页评论"}}}, nil
	}
	return bili.CommentPage{Items: []bili.Comment{{RPID: 5, Author: "小明", Content: map[int]string{3: "热门留言", 2: "最新留言"}[sort], ReplyCount: 1}}, HasMore: true, NextOffset: "page2"}, nil
}

func (s *biliPostService) RepliesByType(_ context.Context, kind int, oid, root int64, page int) (bili.CommentPage, error) {
	if kind != 11 || oid != 91 || root != 5 || page != 1 {
		return bili.CommentPage{}, fmt.Errorf("unexpected thread %d/%d/%d/%d", kind, oid, root, page)
	}
	return bili.CommentPage{Items: []bili.Comment{{RPID: 6, Author: "小红", Content: "楼中楼留言"}}}, nil
}

func (s *biliPostService) PostCommentByType(_ context.Context, kind int, oid, root, parent int64, message string) (bili.Comment, error) {
	if kind != 11 || oid != 91 || root != 5 || parent != 5 {
		return bili.Comment{}, fmt.Errorf("unexpected reply %d/%d/%d/%d", kind, oid, root, parent)
	}
	return bili.Comment{RPID: 9, Author: "我", Content: message}, nil
}

func (s *biliPostService) LikeCommentByType(_ context.Context, kind int, oid, rpid int64, like bool) error {
	s.liked.Store(kind == 11 && oid == 91 && rpid == 5 && like)
	return nil
}

func TestBiliDynamicPostView(t *testing.T) {
	const body = "第一行完整正文\n第二行保留换行"
	pics := []string{"https://i0.hdslb.com/a.jpg", "https://i0.hdslb.com/b.jpg"}
	up := bili.Author{MID: 23, Name: "镜头日记"}
	draw := bili.Video{Title: "沿途风景", Owner: up, PubText: "2小时前", Cover: pics[0], Dynamic: &bili.DynamicPost{ID: "31", Kind: "draw", CommentType: 11, CommentOID: 91, Title: "沿途风景", Topic: "摄影", Text: body, Pictures: pics}}
	word := bili.Video{Title: "纯文字内容", Owner: up, Dynamic: &bili.DynamicPost{ID: "32", Kind: "word", CommentType: 17, CommentOID: 32, Text: "纯文字内容"}}
	fwd := bili.Video{Title: "转发照片", Owner: up, Cover: pics[0], Dynamic: &bili.DynamicPost{ID: "33", Kind: "forward", CommentType: 17, CommentOID: 33, ForwardText: "转发照片", OrigText: "原帖内容", OrigAuthor: bili.Author{MID: 99, Name: "摄影师"}, OrigPictures: pics[:1]}}
	video := bili.Video{Title: "原视频", BVID: "BV1dynall001", Owner: up, Cover: pics[0], Dynamic: &bili.DynamicPost{ID: "34", Kind: "forward", CommentType: 17, CommentOID: 34, ForwardText: "转发视频", OrigBVID: "BV1dynall001", OrigTitle: "原视频", OrigCover: pics[0], OrigAuthor: up}}
	image, err := solidPNG(color.RGBA{R: 37, G: 159, B: 173, A: 255})
	if err != nil {
		t.Fatal(err)
	}
	svc := &biliPostService{stubBiliService: &stubBiliService{
		loggedIn:     true,
		account:      bili.Account{MID: 1, Name: "我"},
		fetchImageFn: func(string) ([]byte, error) { return image, nil },
	}}
	svc.dynamicFn = func(_ context.Context, q bili.DynamicQuery) (bili.DynamicPage, error) {
		if !q.All {
			return bili.DynamicPage{Items: []bili.Video{video}}, nil
		}
		if !q.IncludeText {
			return bili.DynamicPage{}, fmt.Errorf("missing IncludeText")
		}
		if q.Space && q.MID == 23 {
			return bili.DynamicPage{Items: []bili.Video{word}}, nil
		}
		return bili.DynamicPage{Items: []bili.Video{draw, word, fwd, video}}, nil
	}
	a, tt, _ := newBiliTestApp(t, svc)
	tt.SetSize(1280, 850)
	a.switchMode(modeBili)
	a.biliSelectRoot(biliRootDynamic)
	wait := func(text string) { t.Helper(); waitUntil(t, a, tt, text, func() bool { return tt.HasText(text) }) }
	click := func(text string) {
		t.Helper()
		if err := tt.Click(text); err != nil {
			t.Fatalf("%s: %v, %q", text, err, tt.Texts())
		}
		tt.Frame()
	}
	wait("原视频")
	click("综合")
	wait("沿途风景")
	click("沿途风景")
	wait("第二页评论")
	waitUntil(t, a, tt, "decoded photo", func() bool {
		pic, ok := tt.Access("查看原图 1")
		if !ok {
			return false
		}
		pixel := tt.Image().RGBAAt(int(pic.Bounds.X+15), int(pic.Bounds.Y+15))
		return pixel.R < 70 && pixel.G > 130 && pixel.B > 140
	})
	if len(tt.OpenedURLs()) != 0 || a.bili.top().kind != biliPageDynamic || a.bili.player != nil {
		t.Fatal("opened outside the post page")
	}
	for _, text := range []string{body, "#摄影#", "2小时前", "热门留言"} {
		if !tt.HasText(text) {
			t.Fatalf("missing %q in %q", text, tt.Texts())
		}
	}
	tt.SetSize(760, 640)
	tt.Frame()
	pic, ok := tt.Access("查看原图 2")
	input, found := tt.Access("评论输入框")
	if !ok || !found || pic.Bounds.H <= 0 || pic.Bounds.X+pic.Bounds.W > input.Bounds.X || input.Bounds.X+input.Bounds.W > 760 {
		t.Fatalf("narrow picture %v, input %v", pic.Bounds, input.Bounds)
	}
	click("查看原图 2")
	if !a.picViewer.open || a.picViewer.idx != 1 {
		t.Fatal("second picture not selected")
	}
	tt.Key(0, ui.KeyLeft)
	tt.Frame()
	if a.picViewer.idx != 0 {
		t.Fatal("previous picture")
	}
	tt.Key(0, ui.KeyRight)
	tt.Frame()
	if a.picViewer.idx != 1 {
		t.Fatal("next picture")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	if a.picViewer.open || !tt.HasText(body) {
		t.Fatal("escape did not close just preview")
	}
	click("最新")
	wait("最新留言")
	click("最热")
	wait("热门留言")
	click("共 1 条回复 ›")
	wait("楼中楼留言")
	click("点赞评论")
	waitUntil(t, a, tt, "post like", svc.liked.Load)
	click("回复评论")
	tt.Type("我的回复")
	tt.Frame()
	click("发布")
	waitUntil(t, a, tt, "published reply", func() bool { return a.bili.top().post.panel.comments.find(9) != nil && tt.HasText("我的回复") })
	click("浏览器打开")
	if urls := tt.OpenedURLs(); len(urls) != 1 || urls[0] != "https://t.bilibili.com/31" {
		t.Fatalf("explicit URL = %v", urls)
	}
	tt.SetSize(1280, 850)
	tt.Frame()
	click("返回")
	wait("关注动态")
	initial, _ := tt.Access("转发照片")
	tt.Scroll(480, 360, 0, 100)
	tt.Frame()
	before, _ := tt.Access("转发照片")
	if before.Bounds.Y >= initial.Bounds.Y {
		t.Fatalf("feed did not scroll %v -> %v", initial.Bounds, before.Bounds)
	}
	click("转发照片")
	wait("文字评论 33")
	tt.SetSize(760, 850)
	tt.Frame()
	waitUntil(t, a, tt, "portrait aspect ratio", func() bool {
		photo, ok := tt.Access("查看原图 1")
		return ok && photo.Bounds.H > photo.Bounds.W*1.32 && photo.Bounds.H < photo.Bounds.W*1.35
	})
	tt.SetSize(1280, 850)
	tt.Frame()
	if !tt.HasText("摄影师") || !tt.HasText("原帖内容") {
		t.Fatal("original post missing")
	}
	photoBefore, _ := tt.Access("查看原图 1")
	commentsBefore, _ := tt.Access("最热")
	tt.Scroll(400, 380, 0, 170)
	tt.Frame()
	photoAfter, _ := tt.Access("查看原图 1")
	commentsAfter, _ := tt.Access("最热")
	if photoAfter.Bounds.Y >= photoBefore.Bounds.Y || commentsAfter.Bounds.Y != commentsBefore.Bounds.Y {
		t.Fatalf("left and right scroll: photo %v -> %v, comments %v -> %v", photoBefore.Bounds, photoAfter.Bounds, commentsBefore.Bounds, commentsAfter.Bounds)
	}
	click("查看原图 1")
	if !a.picViewer.open || a.picViewer.pics[0].Origin != pics[0] {
		t.Fatal("original photo missing")
	}
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	tt.Key(0, ui.KeyEscape)
	tt.Frame()
	wait("关注动态")
	after, _ := tt.Access("转发照片")
	if before.Bounds.Y != after.Bounds.Y {
		t.Fatalf("return lost scroll position %v -> %v", before.Bounds, after.Bounds)
	}
	click("纯文字内容")
	wait("文字评论 32")
	click("镜头日记")
	click("动态")
	wait("纯文字内容")
	if top := a.bili.top(); top == nil || top.space == nil || !top.space.showPosts || len(top.space.posts.items) != 1 {
		t.Fatal("expected the uploader’s posts in the space, not the following feed")
	}
	click("纯文字内容")
	wait("文字评论 32")
	for range 3 {
		tt.Key(0, ui.KeyBack)
		tt.Frame()
	}
	wait("关注动态")
	click("转发视频")
	wait("文字评论 34")
	click("原视频")
	if a.bili.player == nil || a.bili.player.video.BVID != video.BVID || len(tt.OpenedURLs()) != 1 {
		t.Fatal("original video did not open in player")
	}
}
