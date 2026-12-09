// Copyright 2026 MyDouyin Authors
// SPDX-License-Identifier: Apache-2.0

package app

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/egoist/mygo/ui"

	"douyin/internal/fq"
)

func TestFQReaderCommentsDrawerBubblesRepliesLikesAndDetailReviews(t *testing.T) {
	const (
		bookID      = "7143038691944959011"
		ch1ID       = "7173216089122439711"
		paraCmID    = "7270028228298801972"
		bookRevCmID = "7336081969782539032"
	)
	paras := []string{
		"一个老旧的钨丝灯被黑色的电线悬在屋子中央，闪烁着昏暗的光芒。",
		"静谧的气氛犹如墨汁滴入清水，正在房间内晕染蔓延。",
		"房间的正中央放着一张大圆桌，此刻正滴答作响。",
	}

	var mu sync.Mutex
	var likeActions []int
	var likeCookies []string

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/reader/" + ch1ID:
			fmt.Fprint(w, fqReaderHTMLChapter(bookID, ch1ID, "十日终焉", "杀虫队队员", "第1章 空屋", "", "", paras, nil))
		case "/page/" + bookID:
			raw, _ := json.Marshal(map[string]any{
				"page": map[string]any{
					"bookId":       bookID,
					"bookName":     "十日终焉",
					"author":       "杀虫队队员",
					"abstract":     "当我以为这只是寻常的一天时，却发现自己被捉到了终焉之地。",
					"score":        "9.8",
					"chapterTotal": 1,
					"itemList": []map[string]any{
						{"itemId": ch1ID, "title": "第1章 空屋", "volumeName": "第一卷"},
					},
				},
			})
			fmt.Fprintf(w, `<html><script>window.__INITIAL_STATE__=%s;</script></html>`, raw)
		case "/novel/commentapi/idea/list/" + ch1ID + "/v1/":
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprint(w, `{
				"code": 0,
				"data": {
					"data": {
						"0": {"count": 128, "is_author_comment": true},
						"1": {"count": 15, "is_author_comment": false},
						"10000": {"count": 9, "is_author_comment": false}
					}
				}
			}`)
		case "/novel/commentapi/comment/list/" + ch1ID + "/v1/":
			w.Header().Set("Content-Type", "application/json")
			body, _ := io.ReadAll(r.Body)
			var req struct {
				Sort          int    `json:"sort"`
				Cursor        string `json:"cursor"`
				BusinessParam struct {
					ParaIndex int `json:"para_index"`
				} `json:"business_param"`
			}
			_ = json.Unmarshal(body, &req)
			if req.BusinessParam.ParaIndex == fq.TitleParaIndex {
				fmt.Fprintf(w, `{
					"code": 0,
					"data": {
						"common_list_info": {"cursor": "", "has_more": false, "total": 1},
						"data_list": [{
							"comment": {
								"comment_id": "7602850760020738840",
								"common": {
									"status": 1,
									"group_id": %q,
									"create_timestamp": 1708066340,
									"content": {"text": "本章标题打卡：开始二刷！"},
									"user_info": {"base_info": {"user_name": "二刷书友"}}
								},
								"expand": {"book_id": %q},
								"stat": {"digg_count": 33, "reply_count": 0}
							}
						}]
					}
				}`, ch1ID, bookID)
				return
			}
			if req.Sort == 3 {
				fmt.Fprintf(w, `{
					"code": 0,
					"data": {
						"common_list_info": {"cursor": "", "has_more": false, "total": 1},
						"extra": {"para_content": %q},
						"data_list": [{
							"comment": {
								"comment_id": "7716401123515286296",
								"common": {
									"status": 1,
									"group_id": %q,
									"create_timestamp": 1708069000,
									"content": {"text": "最新段评：刚刚读到这里"},
									"user_info": {"base_info": {"user_name": "新晋读者"}}
								},
								"expand": {"book_id": %q},
								"stat": {"digg_count": 2, "reply_count": 0}
							}
						}]
					}
				}`, paras[req.BusinessParam.ParaIndex], ch1ID, bookID)
				return
			}
			fmt.Fprintf(w, `{
				"code": 0,
				"data": {
					"common_list_info": {"cursor": "", "has_more": false, "total": 128},
					"extra": {"para_content": %q},
					"data_list": [{
						"comment": {
							"comment_id": %q,
							"common": {
								"status": 1,
								"group_id": %q,
								"create_timestamp": 1692685435,
								"content": {"text": "梦始地，全书第一处伏笔！"},
								"user_info": {
									"base_info": {"user_name": "杀虫队队员"},
									"user_tag": {"is_author": true}
								}
							},
							"expand": {"book_id": %q},
							"stat": {"digg_count": 88, "reply_count": 2}
						}
					}]
				}
			}`, paras[req.BusinessParam.ParaIndex], paraCmID, ch1ID, bookID)
		case "/novel/commentapi/comment/list/" + bookID + "/v1/":
			w.Header().Set("Content-Type", "application/json")
			body, _ := io.ReadAll(r.Body)
			var req struct {
				Sort   int    `json:"sort"`
				Cursor string `json:"cursor"`
			}
			_ = json.Unmarshal(body, &req)
			if req.Sort == 3 {
				fmt.Fprintf(w, `{
					"code": 0,
					"data": {
						"common_list_info": {"cursor": "", "has_more": false, "total": 2},
						"extra": {"book_info": {"score": "9.8"}},
						"data_list": [{
							"comment": {
								"comment_id": "7717227753951839038",
								"common": {
									"status": 1,
									"group_id": %q,
									"create_timestamp": 1708090000,
									"content": {"text": "最新书评：五刷依然震撼"},
									"user_info": {"base_info": {"user_name": "夜读人"}}
								},
								"expand": {"book_id": %q, "score": "10"},
								"stat": {"digg_count": 7, "reply_count": 0}
							}
						}]
					}
				}`, bookID, bookID)
				return
			}
			if req.Cursor != "" {
				fmt.Fprintf(w, `{
					"code": 0,
					"data": {
						"common_list_info": {"cursor": "", "has_more": false, "total": 2},
						"extra": {"book_info": {"score": "9.8"}},
						"data_list": [{
							"comment": {
								"comment_id": "7336081969782539099",
								"common": {
									"status": 1,
									"group_id": %q,
									"create_timestamp": 1708066400,
									"content": {"text": "加载更多的第二页书评内容"},
									"user_info": {"base_info": {"user_name": "追更人"}}
								},
								"expand": {"book_id": %q, "score": "10"},
								"stat": {"digg_count": 19, "reply_count": 0}
							}
						}]
					}
				}`, bookID, bookID)
				return
			}
			fmt.Fprintf(w, `{
				"code": 0,
				"data": {
					"common_list_info": {
						"cursor": "{\"session_id\":\"s1\",\"offset\":1}",
						"has_more": true,
						"total": 2
					},
					"extra": {"book_info": {"score": "9.8"}},
					"data_list": [{
						"comment": {
							"comment_id": %q,
							"common": {
								"status": 1,
								"group_id": %q,
								"create_timestamp": 1708066340,
								"content": {"text": "很喜欢这种一环扣一环的群像故事！"},
								"user_info": {"base_info": {"user_name": "雨中燃烧的火焰"}}
							},
							"expand": {"book_id": %q, "score": "10", "score_suffix_text": "观看56小时后点评"},
							"stat": {"digg_count": 78, "reply_count": 2}
						}
					}]
				}
			}`, bookRevCmID, bookID, bookID)
		case "/novel/commentapi/reply/list/" + paraCmID + "/v1/", "/novel/commentapi/reply/list/" + bookRevCmID + "/v1/":
			w.Header().Set("Content-Type", "application/json")
			body, _ := io.ReadAll(r.Body)
			var req struct {
				Cursor string `json:"cursor"`
			}
			_ = json.Unmarshal(body, &req)
			if req.Cursor == "1" {
				fmt.Fprint(w, `{
					"code": 0,
					"data": {
						"comment_list_info": {"cursor": "2", "has_more": false, "total": 2},
						"reply_list": [{
							"reply_id": "8800000000000000002",
							"reply_to_reply_id": "8800000000000000001",
							"reply_to_user_info": {"base_info": {"user_name": "齐夏"}},
							"Common": {
								"status": 1,
								"create_timestamp": 1708067000,
								"content": {"text": "第二条楼中楼回复"},
								"user_info": {"base_info": {"user_name": "乔家劲"}}
							},
							"stat": {"digg_count": 4}
						}]
					}
				}`)
				return
			}
			fmt.Fprint(w, `{
				"code": 0,
				"data": {
					"comment_list_info": {"cursor": "1", "has_more": true, "total": 2},
					"reply_list": [{
						"reply_id": "8800000000000000001",
						"Common": {
							"status": 1,
							"create_timestamp": 1708066800,
							"content": {"text": "第一条楼中楼回复"},
							"user_info": {"base_info": {"user_name": "齐夏"}, "user_tag": {"is_author": false}}
						},
						"stat": {"digg_count": 9}
					}]
				}
			}`)
		case "/novel/commentapi/comment/do_action/v1/":
			w.Header().Set("Content-Type", "application/json")
			body, _ := io.ReadAll(r.Body)
			var req struct {
				ActionType int `json:"action_type"`
			}
			_ = json.Unmarshal(body, &req)
			mu.Lock()
			likeActions = append(likeActions, req.ActionType)
			likeCookies = append(likeCookies, r.Header.Get("Cookie"))
			mu.Unlock()
			fmt.Fprint(w, `{"code":0,"message":"请求成功"}`)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	a, tt := newFQTestApp(t, srv)
	tt.SetSize(1080, 720)
	a.switchMode(modeFanqie)
	a.fqOpenChapter(fq.BuiltinSourceID, bookID, ch1ID, 1)
	waitFQ(t, a, tt, func() bool {
		return a.fq.reader.chapter != nil && a.fq.reader.comments.summary != nil
	}, "chapter and paragraph comment counts load")
	tt.Frame()

	// 1. Inline paragraph comment bubbles are visible by default and can be toggled off/on.
	if _, ok := tt.Find("段评 128"); !ok {
		t.Fatalf("expected inline paragraph comment bubble 0, texts=%q", tt.Texts())
	}
	if _, ok := tt.Find("段评 15"); !ok {
		t.Fatalf("expected inline paragraph comment bubble 1, texts=%q", tt.Texts())
	}
	tt.Click("段评 128")
	waitFQ(t, a, tt, func() bool {
		return a.fq.reader.comments.open && a.fq.reader.comments.paraThread.loaded
	}, "paragraph 0 comments load")
	if !tt.HasText("梦始地，全书第一处伏笔！") || !tt.HasText("作者") {
		t.Fatalf("missing paragraph comment text or author badge: %q", tt.Texts())
	}

	// Toggle inline bubbles off from drawer header -> bubble pills disappear; toggle back on -> restored.
	tt.Click("段评气泡")
	tt.Frame()
	if _, ok := tt.Find("段评 128"); ok {
		t.Fatal("expected paragraph comment bubbles hidden when toggled off")
	}
	tt.Click("段评气泡")
	tt.Frame()
	if _, ok := tt.Find("段评 128"); !ok {
		t.Fatal("expected paragraph comment bubbles restored when toggled on")
	}

	// 2. Switch paragraph comments sort from 最热 to 最新.
	tt.Click("最新")
	waitFQ(t, a, tt, func() bool {
		return a.fq.reader.comments.paraThread.loaded && !a.fq.reader.comments.paraThread.loading
	}, "paragraph latest sort load")
	if !tt.HasText("最新段评：刚刚读到这里") {
		t.Fatalf("expected latest paragraph comment, got %q", tt.Texts())
	}
	tt.Click("最热")
	waitFQ(t, a, tt, func() bool {
		return a.fq.reader.comments.paraThread.loaded && !a.fq.reader.comments.paraThread.loading
	}, "paragraph hot sort reload")

	// 3. Expand 楼中楼 replies and load more replies.
	tt.Click("展开 2 条回复")
	waitFQ(t, a, tt, func() bool {
		rt := a.fq.reader.comments.paraThread.replies[paraCmID]
		return rt != nil && rt.loaded && !rt.loading
	}, "first reply page load")
	if !tt.HasText("第一条楼中楼回复") {
		t.Fatalf("missing first reply: %q", tt.Texts())
	}
	tt.Click("加载更多回复")
	waitFQ(t, a, tt, func() bool {
		rt := a.fq.reader.comments.paraThread.replies[paraCmID]
		return rt != nil && len(rt.items) == 2
	}, "second reply page load")
	if !tt.HasText("第二条楼中楼回复") || !tt.HasText("@齐夏") {
		t.Fatalf("missing second reply or @mention: %q", tt.Texts())
	}

	// 4. Signed-out Like shows prompt without calling do_action; signed-in Like sends action_type=8.
	tt.Click("点赞")
	tt.Frame()
	if !tt.HasText("请先登录番茄账号后再点赞评论") || !tt.HasText("登录账号") {
		t.Fatalf("expected signed-out like prompt, texts=%q", tt.Texts())
	}
	mu.Lock()
	if len(likeActions) != 0 {
		mu.Unlock()
		t.Fatalf("expected 0 do_action calls while signed out, got %v", likeActions)
	}
	mu.Unlock()

	if _, err := a.fq.svc.SetAuthCookieString("sessionid=fanqie_login_ok; uid_tt=1001"); err != nil {
		t.Fatalf("SetAuthCookieString: %v", err)
	}
	a.fq.reloadLocal()
	tt.Frame()
	tt.Click("点赞")
	waitFQ(t, a, tt, func() bool {
		mu.Lock()
		defer mu.Unlock()
		return len(likeActions) == 1
	}, "signed-in like action")
	if _, ok := tt.Find("取消点赞"); !ok {
		t.Fatal("expected button state to flip to 取消点赞 after liking")
	}
	mu.Lock()
	if likeActions[0] != 8 || !strings.Contains(likeCookies[0], "sessionid=fanqie_login_ok") {
		mu.Unlock()
		t.Fatalf("unexpected like request: actions=%v cookies=%v", likeActions, likeCookies)
	}
	mu.Unlock()

	// 5. Switch to 本章 and 书评 tabs inside reader drawer + pagination.
	tt.Click("本章")
	waitFQ(t, a, tt, func() bool {
		return a.fq.reader.comments.chapThread.loaded
	}, "chapter comments load")
	if !tt.HasText("本章热评段落") || !tt.HasText("本章标题打卡：开始二刷！") {
		t.Fatalf("missing chapter scope content: %q", tt.Texts())
	}

	tt.Click("书评")
	waitFQ(t, a, tt, func() bool {
		return a.fq.reader.comments.bookThread.loaded
	}, "reader book reviews load")
	if !tt.HasText("很喜欢这种一环扣一环的群像故事！") || !tt.HasText("★ 9.8") {
		t.Fatalf("missing book review or score: %q", tt.Texts())
	}
	tt.Click("加载更多")
	waitFQ(t, a, tt, func() bool {
		return len(a.fq.reader.comments.bookThread.items) == 2
	}, "reader book reviews page 2")
	if !tt.HasText("加载更多的第二页书评内容") {
		t.Fatalf("missing page 2 book review: %q", tt.Texts())
	}

	// Keyboard shortcut C toggles comments drawer closed and open.
	tt.Key(0, ui.KeyC)
	tt.Frame()
	if a.fq.reader.comments.open {
		t.Fatal("expected shortcut C to close comments drawer")
	}

	// 6. Narrow 500px reader top-bar non-overlap check with new 评论 button included!
	tt.SetSize(500, 620)
	tt.Frame()
	labels := []string{"返回", "目录", "查找", "书签", "评论", "排版"}
	var prevRight float32
	for i, lbl := range labels {
		r, ok := tt.Find(lbl)
		if !ok {
			t.Fatalf("narrow 500px top bar missing %q", lbl)
		}
		if r.X < 0 || r.X+r.W > 500.5 {
			t.Fatalf("narrow 500px button %q out of [0, 500]: %+v", lbl, r)
		}
		if i > 0 && r.X < prevRight-0.5 {
			t.Fatalf("narrow 500px button %q overlaps previous control (X=%.1f < prevRight=%.1f)", lbl, r.X, prevRight)
		}
		prevRight = r.X + r.W
	}

	// 7. Book detail page "书评" entry opens App reviews sheet directly.
	tt.SetSize(1024, 700)
	a.fqPop()
	tt.Frame()
	a.fqOpenBook(fq.BookSummary{SourceID: fq.BuiltinSourceID, BookID: bookID, Title: "十日终焉", Score: "9.8"})
	waitFQ(t, a, tt, func() bool {
		top := a.fq.top()
		return top != nil && top.detail != nil && !top.detail.loading
	}, "book detail load")
	tt.Click("书评")
	waitFQ(t, a, tt, func() bool {
		top := a.fq.top()
		return top != nil && top.detail != nil && top.detail.reviewsOpen && top.detail.reviews.loaded
	}, "detail reviews load")
	if !tt.HasText("很喜欢这种一环扣一环的群像故事！") {
		t.Fatalf("missing detail reviews text: %q", tt.Texts())
	}
}

func TestFQCustomBookSourceGracefullyDisablesAppComments(t *testing.T) {
	a, tt := newFQTestApp(t, nil)
	tt.SetSize(960, 640)
	a.switchMode(modeFanqie)

	// Simulate an open chapter from a custom third-party book source.
	f := a.ensureFQ()
	f.push(&fqPage{kind: fqPageReader, title: "阅读"})
	f.reader.sourceID = "custom-biquge"
	f.reader.bookID = "custom-book-1"
	f.reader.itemID = "custom-ch-1"
	f.reader.chapter = &fq.ChapterContent{
		SourceID:   "custom-biquge",
		BookID:     "custom-book-1",
		ItemID:     "custom-ch-1",
		Title:      "第一章 异界",
		Paragraphs: []string{"第三方书源正文段落一。"},
	}
	tt.Frame()

	tt.Click("评论")
	tt.Frame()
	if !tt.HasText("仅内置番茄小说书源支持同步 App 评论") {
		t.Fatalf("expected custom source notice in reader comments drawer, got %q", tt.Texts())
	}
}
