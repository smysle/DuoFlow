import test from 'node:test'
import assert from 'node:assert/strict'
import { matchTVEpisode } from './static/player.js'

test('TVBox 切线按集匹配，缺集、重名、跨季均等待手选', () => {
  const episode = { title: '第2集', index: 1 }
  const first = { title: 'EP01', index: 1 }
  const second = { title: 'EP02.mkv', index: 0 }
  assert.equal(matchTVEpisode(episode, [second, first]), second)
  assert.equal(matchTVEpisode(episode, [first]), undefined)
  assert.equal(matchTVEpisode(episode, [second, second]), undefined)
  assert.equal(matchTVEpisode({ title: 'S01E02' }, [{ title: 'S02E02' }]), undefined)
})
