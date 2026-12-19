// What the player keeps across episodes, rebuilt <video> elements and visits
// (#944, #1079): the speed, the volume and whether it is muted, and whether
// an episode that ends plays the next.
const key = 'player-prefs'
let sessionPrefs
export const speeds = [0.5, 0.75, 1, 1.25, 1.5, 2]

export function loadPrefs(store) {
  let saved
  try {
    saved = !store && sessionPrefs ? sessionPrefs : JSON.parse((store ?? globalThis.localStorage).getItem(key))
  } catch { /* 无法读取时沿用默认值 */ }
  saved = saved && typeof saved === 'object' ? saved : {}
  const { rate, volume } = saved
  return {
    rate: Number.isFinite(rate) && rate >= 0.25 && rate <= 4 ? rate : 1,
    volume: Number.isFinite(volume) ? Math.min(1, Math.max(0, volume)) : 1,
    muted: saved.muted === true,
    autoNext: saved.autoNext !== false,
  }
}

export function savePrefs(patch, store) {
  const prefs = { ...loadPrefs(store), ...patch }
  try {
    const storage = store ?? globalThis.localStorage
    storage.setItem(key, JSON.stringify(prefs))
    if (!store) sessionPrefs = undefined
  } catch {
    if (!store) sessionPrefs = prefs
  }
  return prefs
}

// keepPrefs puts the saved volume and speed on video, again at each step of
// a load (a new src resets the speed to 1 in some browsers), and saves what
// the viewer changes.
export function keepPrefs(video, signal, store, live = false) {
  const { volume, muted } = loadPrefs(store)
  if (video.volume !== volume) video.volume = volume
  video.muted = muted
  video.addEventListener('volumechange', () => savePrefs({ volume: video.volume, muted: video.muted }, store), { signal })
  if (live) return
  const restore = () => {
    const { rate } = loadPrefs(store)
    video.defaultPlaybackRate = rate
    if (video.playbackRate !== rate) video.playbackRate = rate
  }
  restore()
  for (const type of ['loadstart', 'loadedmetadata', 'canplay', 'playing']) video.addEventListener(type, restore, { signal })
  // A load resets the speed before there is metadata; a change after is the viewer's.
  video.addEventListener('ratechange', () => {
    if (video.readyState >= 1 && video.playbackRate > 0) savePrefs({ rate: video.playbackRate }, store)
  }, { signal })
}

// nextEpisode is the episode after index in episodes, or undefined.
export function nextEpisode(episodes, index) {
  let next
  for (const episode of episodes) {
    if (episode.index > index && (!next || episode.index < next.index)) next = episode
  }
  return next
}

// onEnded calls next once each time video plays to its end: on ended, or,
// for a stream whose length the browser never learns (the H.264 transcode),
// on a stall within a second of the length core gave.
export function onEnded(video, durationSec, next, signal) {
  let done = false
  const end = () => {
    if (done || signal.aborted) return
    done = true
    next()
  }
  video.addEventListener('play', () => { done = false }, { signal })
  video.addEventListener('ended', end, { signal })
  const stalled = () => {
    const known = Number.isFinite(video.duration) && video.duration > 1
    if (!known && !video.seeking && durationSec > 1 && video.currentTime >= durationSec - 1) end()
  }
  for (const type of ['waiting', 'stalled']) video.addEventListener(type, stalled, { signal })
}
