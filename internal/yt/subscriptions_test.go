package yt

import (
	"encoding/json"
	"net/http"
	"slices"
	"testing"
)

func TestSubscriptionsGroupedUpdates(t *testing.T) {
	c, tr := newSessionTestClient(t)
	tr.login(t, c, "A")
	browse := func(cursor, response string) FeedPage {
		t.Helper()
		var page FeedPage
		var err error
		done := make(chan struct{})
		go func() {
			page, err = c.Subscriptions(t.Context(), cursor)
			close(done)
		}()
		req := tr.next(t, "/youtubei/v1/browse")
		var body struct{ BrowseID, Continuation string }
		if err := json.NewDecoder(req.Body).Decode(&body); err != nil {
			t.Fatal(err)
		}
		if body.Continuation != cursor || (cursor == "") != (body.BrowseID == BrowseSubs) {
			t.Fatalf("wrong subscriptions request: %+v", body)
		}
		req.respond(http.StatusOK, response)
		<-done
		if err != nil {
			t.Fatal(err)
		}
		return page
	}
	page := browse("", `{
		"contents":{"richGridRenderer":{"contents":[
			{"richItemRenderer":{"content":{"lockupViewModel":{"contentType":"LOCKUP_CONTENT_TYPE_VIDEO","contentId":"M7lc1UVf-VE","metadata":{"lockupMetadataViewModel":{"title":{"content":"First"}}}}}}},
			{"richSectionRenderer":{"content":{"richShelfRenderer":{"contents":[
				{"richItemRenderer":{"content":{"lockupViewModel":{
					"contentType":"LOCKUP_CONTENT_TYPE_SHORTS",
					"rendererContext":{"commandContext":{"onTap":{"innertubeCommand":{"reelWatchEndpoint":{"videoId":"abcdefghijk"}}}}},
					"metadata":{"lockupMetadataViewModel":{"title":{"content":"New Short"}}}
				}}}},
				{"shortsLockupViewModel":{"onTap":{"innertubeCommand":{"reelWatchEndpoint":{"videoId":"LXb3EKWsInQ"}}},"overlayMetadata":{"primaryText":{"content":"Shelf Short"}}}},
				{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"shelf"}}}}
			]}}}},
			{"itemSectionRenderer":{"contents":[
				{"reelShelfRenderer":{"items":[{"reelItemRenderer":{"videoId":"dQw4w9WgXcQ","headline":{"simpleText":"Reel"}}}]}},
				{"shelfRenderer":{"content":{"gridRenderer":{"items":[
					{"gridVideoRenderer":{"videoId":"abcdefghijk","title":"Duplicate"}},
					{"gridVideoRenderer":{"videoId":"rFZHOHl-L8A","title":"Last"}},
					{"tileRenderer":{"contentType":"TILE_CONTENT_TYPE_VIDEO","onSelectCommand":{"watchEndpoint":{"videoId":"b1234567890","playlistId":"UU1"}},"metadata":{"tileMetadataRenderer":{"title":"Upload"}}}}
				]}}}}
			]}},
			{"lockupViewModel":{"contentType":"LOCKUP_CONTENT_TYPE_PLAYLIST","contentId":"PL123456789","metadata":{"lockupMetadataViewModel":{"title":"List"}}}},
			{"playlistRenderer":{"title":"Playable list","navigationEndpoint":{"watchEndpoint":{"videoId":"M7lc1UVf-VE","playlistId":"PL1"}}}},
			{"lockupViewModel":{"contentType":"LOCKUP_CONTENT_TYPE_CHANNEL","contentId":"UC123456789","metadata":{"lockupMetadataViewModel":{"title":"Channel"}}}},
			{"continuationItemRenderer":{"continuationEndpoint":{"continuationCommand":{"token":"updates"}}}}
		]}},
		"frameworkUpdates":{"entityBatchUpdate":{"mutations":[{"payload":{"videoRenderer":{"videoId":"aaaaaaaaaaa","title":"Off feed"}}}]}}
	}`)
	var titles []string
	for _, v := range page.Items {
		titles = append(titles, v.Title)
	}
	if !slices.Equal(titles, []string{"First", "New Short", "Shelf Short", "Reel", "Last", "Upload"}) || page.Continuation != "updates" || !page.HasMore {
		t.Fatalf("subscriptions = %v, continuation = %q", titles, page.Continuation)
	}
	for i, id := range []string{"abcdefghijk", "LXb3EKWsInQ", "dQw4w9WgXcQ"} {
		if v := page.Items[i+1]; v.ID != id || !v.IsShort {
			t.Errorf("short %d = %+v", i, v)
		}
	}
	page = browse(page.Continuation, `{"continuationContents":{"sectionListContinuation":{"contents":[
		{"shelfRenderer":{"content":{"horizontalListRenderer":{"items":[
			{"tileRenderer":{"contentType":"TILE_CONTENT_TYPE_SHORTS","onSelectCommand":{"reelWatchEndpoint":{"videoId":"mnopqrstuvw"}},"metadata":{"tileMetadataRenderer":{"title":"TV Short"}}}}
		]}}}}
	]}}}`)
	if len(page.Items) != 1 || page.Items[0].ID != "mnopqrstuvw" || !page.Items[0].IsShort || page.HasMore {
		t.Fatalf("TV subscriptions = %+v", page)
	}
}
