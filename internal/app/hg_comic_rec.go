package app

import (
	"context"
	"slices"
	"strings"
	"time"

	"douyin/internal/hg"
)

const (
	hgComicDiscoverChannel = "漫剧"
	hgComicRecMinCount     = 6
	hgComicRecMaxCount     = 20
	hgComicRecFetchTimeout = 8 * time.Second
	hgComicRecHeatTimeout  = 5 * time.Second
)

// hgIsComicSeries reports whether s is a motion comic / animated short drama
// (漫剧 / 动态漫 / AI 漫剧) from its content type, category, tags, or title.
func hgIsComicSeries(s hg.Series) bool {
	if s.ContentType == hg.ContentTypeMotionComic {
		return true
	}
	if hgHasComicKeyword(s.Category) || hgHasComicKeyword(s.Title) {
		return true
	}
	for _, tag := range s.Tags {
		if hgHasComicKeyword(tag) {
			return true
		}
	}
	return false
}

func hgHasComicKeyword(raw string) bool {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return false
	}
	for _, kw := range []string{"漫剧", "动态漫", "动漫", "动画", "ai剧", "ai漫"} {
		if strings.Contains(s, kw) {
			return true
		}
	}
	return false
}

// hgInferComicContext decides whether a newly opened detail page should start
// in comic mode based on the seed series, active navigation surface, and local
// 漫剧 discover membership.
func hgInferComicContext(h *hgApp, seed hg.Series) bool {
	if hgIsComicSeries(seed) {
		return true
	}
	if h == nil {
		return false
	}
	if seed.ID != "" && h.discPages != nil {
		if l := h.discPages[hgComicDiscoverChannel]; l != nil && l.seen[seed.ID] {
			return true
		}
	}
	if top := h.top(); top != nil {
		switch top.kind {
		case hgPageSearch:
			if top.search != nil && (top.search.filter == hg.SearchComic || top.search.filter == hg.SearchAIComic) {
				return true
			}
		case hgPageDetail:
			// Inherit comic mode when following comic recommendations, but not
			// when clicking out of a generic 「更多好剧」 fallback row.
			if top.isComic && !top.recFallback {
				return true
			}
		}
		return false
	}
	switch h.root {
	case hgRootDiscover:
		return h.discChannel == hgComicDiscoverChannel
	case hgRootOrbit:
		return h.orbit.source == hgOrbitComic
	case hgRootFilter:
		return strings.Contains(strings.ToLower(h.filterGenre), "comic")
	case hgRootRank:
		for _, rc := range h.rankContents {
			if rc.ID == h.rankContent {
				return hgHasComicKeyword(rc.Name)
			}
		}
		return strings.Contains(strings.ToLower(h.rankContent), "comic")
	}
	return false
}

// hgDetailRecTitle returns the section heading for a detail page's
// recommendations: 「更多好剧」 when a comic detail page had to fall back to
// generic non-comic recommendations, otherwise 「相关推荐」 (#401).
func hgDetailRecTitle(p *hgPage) string {
	if p != nil && p.isComic && p.recFallback {
		return "更多好剧"
	}
	return "相关推荐"
}

func hgDetailExcludeIDs(p *hgPage) map[string]bool {
	exclude := map[string]bool{}
	if p == nil {
		return exclude
	}
	if p.seriesID != "" {
		exclude[p.seriesID] = true
	}
	for _, sn := range p.seasons {
		if sn.SeriesID != "" {
			exclude[sn.SeriesID] = true
		}
	}
	return exclude
}

// hgPruneDetailRecommends drops the active series and any of its seasons from
// p.recommends once Seasons finishes loading.
func hgPruneDetailRecommends(p *hgPage) {
	if p == nil || len(p.recommends) == 0 {
		return
	}
	exclude := hgDetailExcludeIDs(p)
	if len(exclude) == 0 {
		return
	}
	out := p.recommends[:0]
	for _, rec := range p.recommends {
		if rec.ID != "" && exclude[rec.ID] {
			continue
		}
		out = append(out, rec)
	}
	p.recommends = out
}

func hgComicDiscoverSnapshot(h *hgApp) []hg.Series {
	if h == nil || h.discPages == nil {
		return nil
	}
	l := h.discPages[hgComicDiscoverChannel]
	if l == nil || len(l.items) == 0 {
		return nil
	}
	return slices.Clone(l.items)
}

func hgComicSearchKeyword(s hg.Series) string {
	if cat := strings.TrimSpace(s.Category); cat != "" && !hgHasComicKeyword(cat) {
		return cat
	}
	for _, tag := range s.Tags {
		if t := strings.TrimSpace(tag); t != "" && !hgHasComicKeyword(t) {
			return t
		}
	}
	return ""
}

// hgLoadDetailRecommends loads p.recommends for series id. For comic series it
// prioritizes comic recommendations (from SeriesRecommend, local/live 漫剧
// discover, and optional comic search) and marks p.recFallback=true when it
// must fall back to generic non-comic SeriesRecommend items (#401).
func (a *app) hgLoadDetailRecommends(p *hgPage, gen int, id string) {
	h := a.hg
	if h == nil || h.svc == nil || p == nil || id == "" {
		return
	}
	p.recGen++
	p.recLoading = true
	recGen := p.recGen
	isComic := p.isComic
	exclude := hgDetailExcludeIDs(p)
	cachedComics := hgComicDiscoverSnapshot(h)
	searchKeyword := hgComicSearchKeyword(p.series)
	svc := h.svc

	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), hgRequestTimeout)
		recs, recErr := svc.SeriesRecommend(ctx, id)
		cancel()

		if !isComic {
			a.post(func() {
				if p.gen != gen || p.recGen != recGen {
					return
				}
				p.recLoading = false
				if recErr == nil {
					p.recommends = hgFilterExcludedSeries(recs, hgDetailExcludeIDs(p))
					p.recFallback = false
					h.saveDetailCache(p)
				}
			})
			return
		}

		finalRecs, fallback, ok := hgResolveComicRecommends(svc, recs, recErr, cachedComics, exclude, searchKeyword)
		a.post(func() {
			if p.gen != gen || p.recGen != recGen {
				return
			}
			p.recLoading = false
			if !ok {
				return
			}
			p.recommends = hgFilterExcludedSeries(finalRecs, hgDetailExcludeIDs(p))
			p.recFallback = fallback
			h.saveDetailCache(p)
		})
	}()
}

func hgResolveComicRecommends(
	svc hg.Service,
	rawRecs []hg.Series,
	recErr error,
	cachedComics []hg.Series,
	exclude map[string]bool,
	searchKeyword string,
) (items []hg.Series, fallback bool, ok bool) {
	cachedIDs := make(map[string]bool, len(cachedComics))
	for _, s := range cachedComics {
		if s.ID != "" {
			cachedIDs[s.ID] = true
		}
	}

	seenComic := map[string]bool{}
	var comics []hg.Series
	addComic := func(s hg.Series) {
		if len(comics) >= hgComicRecMaxCount {
			return
		}
		if s.ID != "" {
			if exclude[s.ID] || seenComic[s.ID] {
				return
			}
			seenComic[s.ID] = true
		}
		if s.ContentType == 0 {
			s.ContentType = hg.ContentTypeMotionComic
		}
		comics = append(comics, s)
	}

	// 1. Keep any comic entries already returned by SeriesRecommend.
	for _, rec := range rawRecs {
		if hgIsComicSeries(rec) || (rec.ID != "" && cachedIDs[rec.ID]) {
			addComic(rec)
		}
	}

	// 2. Supplement from locally cached 漫剧 discover list first (zero latency,
	//    often already hydrated with heat).
	if len(comics) < hgComicRecMaxCount {
		for _, s := range cachedComics {
			addComic(s)
		}
	}

	// 3. When still short on comic titles, fetch the live 漫剧 discover channel.
	var needHydrate []string
	appendFetched := func(fetched []hg.Series) {
		for _, s := range fetched {
			before := len(comics)
			addComic(s)
			if len(comics) > before && s.ID != "" && strings.TrimSpace(s.Score) == "" {
				needHydrate = append(needHydrate, s.ID)
			}
		}
	}
	if len(comics) < hgComicRecMinCount {
		dctx, dcancel := context.WithTimeout(context.Background(), hgComicRecFetchTimeout)
		if page, err := svc.Discover(dctx, hgComicDiscoverChannel, ""); err == nil {
			appendFetched(page.Items)
		}
		dcancel()
	}

	// 4. Optional comic-filtered search by genre/tag if still under target.
	if len(comics) < hgComicRecMinCount && searchKeyword != "" {
		sctx, scancel := context.WithTimeout(context.Background(), hgComicRecFetchTimeout)
		if page, err := svc.Search(sctx, searchKeyword, "", hg.SearchComic); err == nil {
			appendFetched(page.Items)
		}
		scancel()
	}

	// Best-effort heat hydration for newly fetched comic candidates (#400 parity).
	if len(needHydrate) > 0 {
		batchIDs := needHydrate[:min(len(needHydrate), hgDiscoverHydrateBatchSize)]
		hctx, hcancel := context.WithTimeout(context.Background(), hgComicRecHeatTimeout)
		if details, err := svc.GetSeriesBatch(hctx, batchIDs); err == nil && len(details) > 0 {
			byID := make(map[string]hg.Series, len(details))
			for _, det := range details {
				if det.ID != "" {
					byID[det.ID] = det
				}
			}
			for i := range comics {
				if det, found := byID[comics[i].ID]; found {
					comics[i] = mergeHGDiscoverMeta(comics[i], det)
				}
			}
		}
		hcancel()
	}

	if len(comics) > 0 {
		return comics, false, true
	}

	generic := hgFilterExcludedSeries(rawRecs, exclude)
	if recErr != nil && len(generic) == 0 {
		return nil, false, false
	}
	return generic, len(generic) > 0, true
}

func hgFilterExcludedSeries(items []hg.Series, exclude map[string]bool) []hg.Series {
	if len(items) == 0 {
		return nil
	}
	seen := make(map[string]bool, len(items))
	out := make([]hg.Series, 0, len(items))
	for _, s := range items {
		if s.ID != "" {
			if exclude[s.ID] || seen[s.ID] {
				continue
			}
			seen[s.ID] = true
		}
		out = append(out, s)
	}
	return out
}
