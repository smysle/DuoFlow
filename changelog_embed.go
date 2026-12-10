package main

import (
	_ "embed"

	"douyin/internal/app"
)

//go:embed CHANGELOG.md
var embeddedChangelog string

func init() {
	app.SetEmbeddedChangelog(embeddedChangelog)
}
