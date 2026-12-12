package core

import "slices"

// A collection keeps its own history key while the selected episode names
// the platform video used for playback, comments and interactions.
func collectionDetail(card MediaCard, eps []Episode) Detail {
	card.TotalEpisodes = len(eps)
	return Detail{Card: card, ResumeRouteID: "collection", Routes: []Route{{ID: "collection", Name: "合集", Episodes: eps}}}
}

func collectionEpisode(d Detail, req PlayRequest) Episode {
	eps := d.Routes[0].Episodes
	if req.EpisodeID != "" {
		if i := slices.IndexFunc(eps, func(e Episode) bool { return e.ID == req.EpisodeID }); i >= 0 {
			return eps[i]
		}
	}
	return eps[min(max(req.EpisodeIndex, 0), len(eps)-1)]
}

func setCollection(s *PlaySession, d Detail, ep Episode) {
	r := d.Routes[0]
	s.ID, s.CurrentEpisodeIndex, s.Episodes = d.Card.ID, ep.Index, r.Episodes
	s.Routes = []RouteRef{{ID: r.ID, Name: r.Name, Active: true}}
}
