package media

import (
	"encoding/binary"
	"math"
	"math/rand/v2"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"
)

const testRate = 48000

// sine is a stereo 1 kHz sine at amp; at 1 kHz K-weighting cancels BS.1770's
// -0.691 offset, so a stereo sine at amp measures 20*log10(amp) LUFS.
func sine(amp float64, frames, start int) [][]float32 {
	l, r := make([]float32, frames), make([]float32, frames)
	for i := range frames {
		v := float32(amp * math.Sin(2*math.Pi*1000*float64(start+i)/testRate))
		l[i], r[i] = v, v
	}
	return [][]float32{l, r}
}

// play feeds chans through p in 10 ms render blocks.
func play(p *LoudnessProcessor, chans [][]float32) {
	const block = testRate / 100
	for i := 0; i < len(chans[0]); i += block {
		end := min(i+block, len(chans[0]))
		p.ProcessNonInterleaved([][]float32{chans[0][i:end], chans[1][i:end]}, end-i)
	}
}

func interleave(chans [][]float32) []float32 {
	out := make([]float32, 0, len(chans)*len(chans[0]))
	for i := range chans[0] {
		for _, ch := range chans {
			out = append(out, ch[i])
		}
	}
	return out
}

func lufsOf(t *testing.T, chans [][]float32) float64 {
	t.Helper()
	l, _, ok := MeasureLUFSInterleaved(interleave(chans), testRate, len(chans))
	if !ok {
		t.Fatal("no loudness measured")
	}
	return l
}

func peakOf(chans [][]float32) float64 {
	var p float64
	for _, ch := range chans {
		for _, v := range ch {
			p = max(p, math.Abs(float64(v)))
		}
	}
	return p
}

func tail(chans [][]float32, frames int) [][]float32 {
	n := len(chans[0])
	return [][]float32{chans[0][n-frames:], chans[1][n-frames:]}
}

func TestLoudnessKWeightCoefficients48k(t *testing.T) {
	t.Parallel()
	var f kWeightFilter
	f.init(48000)
	// ITU-R BS.1770-4 Table 1 (pre-filter) and Table 2 (RLB filter).
	want := []float64{1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585,
		1, -2, 1, -1.99004745483398, 0.99007225036621}
	got := []float64{f.shelf.b0, f.shelf.b1, f.shelf.b2, f.shelf.a1, f.shelf.a2,
		f.highpass.b0, f.highpass.b1, f.highpass.b2, f.highpass.a1, f.highpass.a2}
	for i := range want {
		if math.Abs(got[i]-want[i]) > 1e-8 {
			t.Errorf("coefficient %d = %.14f, want %.14f", i, got[i], want[i])
		}
	}
}

func TestLoudnessLoudConverges(t *testing.T) {
	t.Parallel()
	p := NewLoudnessProcessor()
	p.Reset(testRate, 2, LoudnessMeta{})
	s := sine(dbToLinear(-6), testRate/2, 0)
	play(p, s)
	got := lufsOf(t, tail(s, testRate/10))
	t.Logf("-6 LUFS in, after 500 ms: %.2f LUFS out, gain %.2f dB", got, linearToDB(p.CurrentGain()))
	if math.Abs(got-LoudnessTargetLUFS) > 1.5 {
		t.Fatalf("output %.2f LUFS after 500 ms, want %.1f ± 1.5", got, LoudnessTargetLUFS)
	}
}

func TestLoudnessQuietBoosts(t *testing.T) {
	t.Parallel()
	p := NewLoudnessProcessor()
	p.Reset(testRate, 2, LoudnessMeta{})
	s := sine(dbToLinear(-26), 3*testRate, 0)
	play(p, s)
	t.Logf("-26 LUFS in, after 3 s: gain %.3f, peak %.3f, last 100 ms %.2f LUFS", p.CurrentGain(), peakOf(s), lufsOf(t, tail(s, testRate/10)))
	if p.CurrentGain() <= 1.5 {
		t.Fatalf("gain %.3f, want > 1.5", p.CurrentGain())
	}
	if peakOf(s) > 0.99 {
		t.Fatalf("peak %.3f, want <= 0.99", peakOf(s))
	}
}

func TestLoudnessBlastIsLimitedAndCut(t *testing.T) {
	t.Parallel()
	p := NewLoudnessProcessor()
	p.Reset(testRate, 2, LoudnessMeta{})
	play(p, sine(dbToLinear(-16), testRate, 0))
	before := p.CurrentGain()

	// Start the blast on a crest: 1.26 before any gain.
	blast := sine(dbToLinear(-16+18), testRate/5, testRate+12)
	first := [][]float32{blast[0][:1], blast[1][:1]}
	p.ProcessNonInterleaved(first, 1)
	if v := math.Abs(float64(first[0][0])); v >= 0.99 {
		t.Fatalf("first blast sample %.4f, want < 0.99", v)
	}
	play(p, [][]float32{blast[0][1:], blast[1][1:]})
	cut := linearToDB(p.CurrentGain() / before)
	t.Logf("+18 dB blast: peak %.4f, gain %.2f dB after 200 ms", peakOf(blast), cut)
	if peakOf(blast) >= 0.99 {
		t.Fatalf("blast peak %.4f, want < 0.99", peakOf(blast))
	}
	if cut > -6 {
		t.Fatalf("gain moved %.2f dB in 200 ms of blast, want at least 6 dB down", cut)
	}
}

func TestLoudnessSilenceHoldsGain(t *testing.T) {
	t.Parallel()
	p := NewLoudnessProcessor()
	p.Reset(testRate, 2, LoudnessMeta{})
	play(p, sine(dbToLinear(-6), testRate, 0))
	held := p.CurrentGain()

	rng := rand.New(rand.NewPCG(1, 2))
	amp := dbToLinear(-65) * math.Sqrt(3) // uniform noise with -65 dBFS RMS
	noise := [][]float32{make([]float32, 5*testRate), make([]float32, 5*testRate)}
	for _, ch := range noise {
		for i := range ch {
			ch[i] = float32(amp * (2*rng.Float64() - 1))
		}
	}
	// The first block still holds the K-filter's tail of the sine.
	play(p, [][]float32{noise[0][:testRate/100], noise[1][:testRate/100]})
	settled := p.CurrentGain()
	play(p, [][]float32{noise[0][testRate/100:], noise[1][testRate/100:]})
	t.Logf("gain %.6f after the sine, %.6f after its tail, %.6f after 5 s of silence", held, settled, p.CurrentGain())
	if p.CurrentGain() != settled {
		t.Fatalf("gain drifted from %.6f to %.6f over 5 s of silence", settled, p.CurrentGain())
	}
}

func TestLoudnessProcessDoesNotAllocate(t *testing.T) {
	p := NewLoudnessProcessor()
	p.Reset(testRate, 2, NewLoudnessMeta(-10, 0.9))
	s := sine(0.9, 4096, 0)
	if n := testing.AllocsPerRun(100, func() { p.ProcessNonInterleaved(s, 4096) }); n != 0 {
		t.Fatalf("ProcessNonInterleaved allocates %v times per call", n)
	}
	pcm := interleave(s)
	if n := testing.AllocsPerRun(100, func() { p.ProcessInterleaved(pcm, 4096, 2) }); n != 0 {
		t.Fatalf("ProcessInterleaved allocates %v times per call", n)
	}
}

func TestMeasureLUFSInterleaved(t *testing.T) {
	t.Parallel()
	for _, dbfs := range []float64{0, -16} {
		got, peak, ok := MeasureLUFSInterleaved(interleave(sine(dbToLinear(dbfs), 3*testRate, 0)), testRate, 2)
		t.Logf("%g dBFS stereo 1 kHz sine: %.3f LUFS, peak %.4f", dbfs, got, peak)
		if !ok || math.Abs(got-dbfs) > 0.5 {
			t.Errorf("%g dBFS sine measured %.3f LUFS (ok=%v), want %g ± 0.5", dbfs, got, ok, dbfs)
		}
	}
	if _, _, ok := MeasureLUFSInterleaved(nil, testRate, 2); ok {
		t.Error("empty input measured")
	}
	if _, _, ok := MeasureLUFSInterleaved(interleave(sine(dbToLinear(-60), testRate, 0)), testRate, 2); ok {
		t.Error("audio below the silence gate measured")
	}
}

func TestScalarLeveler(t *testing.T) {
	t.Parallel()
	nominal := dbToLinear(-LoudnessScalarHeadroomDB)
	s := NewScalarLeveler(LoudnessMeta{})
	for _, v := range []float64{0, 0.137, 0.5, 1, 1.5, 2.5, MaxVolumeGain} {
		if got := s.EffectiveVolume(v, false); got != v {
			t.Errorf("disabled EffectiveVolume(%v) = %v", v, got)
		}
	}
	if got := s.EffectiveVolume(MaxVolumeGain+1, false); got != MaxVolumeGain {
		t.Errorf("disabled EffectiveVolume(>max) = %v, want %v", got, MaxVolumeGain)
	}
	if got := s.EffectiveVolume(1, true); math.Abs(got-nominal) > 1e-9 {
		t.Errorf("no metadata: volume %v, want nominal %v", got, nominal)
	}
	// When levelling is enabled without metadata, volume stays at full scale
	// (no static headroom cut) and clamps cleanly at 1.0 for boost values > 1.
	if got := s.EffectiveVolume(2.0, true); got < 0.99 || got > 1.0 {
		t.Errorf("no metadata at 200%%: volume %v, want near 1.0", got)
	}

	loud := NewScalarLeveler(NewLoudnessMeta(-7.5, 1.0)).Gain()
	quiet := NewScalarLeveler(NewLoudnessMeta(-22, 0.3)).Gain()
	t.Logf("seeded gain: -7.5 LUFS %.3f, -22 LUFS %.3f, nominal %.3f", loud, quiet, nominal)
	if want := nominal * dbToLinear(LoudnessTargetLUFS+7.5); math.Abs(loud-want) > 1e-9 {
		t.Errorf("-7.5 LUFS seeded gain %.3f, want %.3f", loud, want)
	}
	if quiet < nominal || quiet > 1 {
		t.Errorf("-22 LUFS seeded gain %.3f, want in [%.3f, 1]", quiet, nominal)
	}

	tick := 50 * time.Millisecond
	l := NewScalarLeveler(NewLoudnessMeta(LoudnessTargetLUFS, 0))
	for range 5 { // 250 ms of a -4 LUFS blast, which wants 10 dB less
		l.ObserveLUFS(-4, tick)
	}
	if cut := linearToDB(l.Gain() / nominal); cut > -7 {
		t.Errorf("ObserveLUFS: 250 ms of a 10 dB blast cut %.2f dB, want at least 7", cut)
	}
	held := l.Gain()
	for range 100 {
		l.ObserveLUFS(-65, tick)
	}
	if l.Gain() != held {
		t.Errorf("ObserveLUFS: silence moved gain %v → %v", held, l.Gain())
	}

	pk := NewScalarLeveler(NewLoudnessMeta(LoudnessTargetLUFS, 0))
	for range 6 { // 300 ms of full-scale peaks read as a -12 LUFS stream
		pk.ObservePeak(1.0, tick)
	}
	wantPeakDB := scalarGainDB(-scalarCrestDB)
	if got := linearToDB(pk.Gain()); math.Abs(got-wantPeakDB) > 0.5 {
		t.Errorf("ObservePeak: gain %.2f dB after 300 ms of full-scale peaks, want %.1f ± 0.5", got, wantPeakDB)
	}
	held = pk.Gain()
	for range 100 {
		pk.ObservePeak(0.001, tick)
	}
	if pk.Gain() != held {
		t.Errorf("ObservePeak: silence moved gain %v → %v", held, pk.Gain())
	}
}

// Regression for #464: enabling 音量均衡 on Windows (ScalarLeveler) must not
// crush normal -14 LUFS, quiet, or unmeasured desktop streams, and toggling it
// off must not cause a jarring volume jump on normal content.
func TestLoudnessNormDoesNotCrushNormalDesktopAudio(t *testing.T) {
	t.Parallel()
	const userVol = 0.8

	for _, tc := range []struct {
		name string
		meta LoudnessMeta
	}{
		{"unmeasured", LoudnessMeta{}},
		{"standard_-14_LUFS", NewLoudnessMeta(-14.0, 0.9)},
		{"moderate_-16_LUFS", NewLoudnessMeta(-16.0, 0.8)},
		{"quiet_-22_LUFS", NewLoudnessMeta(-22.0, 0.4)},
	} {
		s := NewScalarLeveler(tc.meta)
		off := s.EffectiveVolume(userVol, false)
		on := s.EffectiveVolume(userVol, true)
		if math.Abs(on-off) > 1e-9 {
			t.Errorf("%s: EffectiveVolume(on)=%.4f vs off=%.4f (%.2f dB drop), want 0 dB drop", tc.name, on, off, linearToDB(on/off))
		}
	}

	// Loud -6 LUFS streams are still attenuated cleanly down to -14 LUFS (-8 dB).
	loud := NewScalarLeveler(NewLoudnessMeta(-6.0, 1.0))
	gotDB := linearToDB(loud.EffectiveVolume(userVol, true) / userVol)
	if math.Abs(gotDB-(-8.0)) > 0.1 {
		t.Errorf("loud -6 LUFS stream gain = %+.2f dB, want -8.0 dB", gotDB)
	}

	// Normal speech/video peaking at -2 dBFS (~ -14 LUFS) stays at full volume under WASAPI peak metering.
	metered := NewScalarLeveler(LoudnessMeta{})
	for range 60 {
		metered.ObservePeak(dbToLinear(-2.0), 50*time.Millisecond)
	}
	if got := metered.EffectiveVolume(userVol, true); math.Abs(got-userVol) > 0.02 {
		t.Errorf("metered -2 dBFS stream volume = %.4f, want ~%.4f", got, userVol)
	}
}

// TestLoudnessEBUR128Live renders a loud and a quiet programme through the
// processor and has ffmpeg's EBU R128 meter judge both input and output.
func TestLoudnessEBUR128Live(t *testing.T) {
	t.Parallel()
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Skip("ffmpeg not on PATH")
	}
	dir := t.TempDir()
	for _, c := range []struct {
		name string
		dbfs float64
	}{{"loud", -6}, {"quiet", -24}} {
		// 20 s of 1 kHz with a slow ±3 dB swell, so the level keeps moving.
		frames := 20 * testRate
		in := [][]float32{make([]float32, frames), make([]float32, frames)}
		for i := range frames {
			ts := float64(i) / testRate
			v := float32(dbToLinear(c.dbfs+3*math.Sin(2*math.Pi*0.5*ts)) * math.Sin(2*math.Pi*1000*ts))
			in[0][i], in[1][i] = v, v
		}
		ownIn, _, _ := MeasureLUFSInterleaved(interleave(in), testRate, 2)
		inPath := filepath.Join(dir, c.name+"-in.wav")
		writeFloatWAV(t, inPath, interleave(in))

		p := NewLoudnessProcessor()
		p.Reset(testRate, 2, LoudnessMeta{})
		play(p, in)
		outPath := filepath.Join(dir, c.name+"-out.wav")
		writeFloatWAV(t, outPath, interleave(in))

		inI, inTP := ebur128(t, ffmpeg, inPath)
		outI, outTP := ebur128(t, ffmpeg, outPath)
		t.Logf("%s: in  I %.1f LUFS (ours %.2f) TP %.1f dBTP; out I %.1f LUFS TP %.1f dBTP", c.name, inI, ownIn, inTP, outI, outTP)
		if math.Abs(ownIn-inI) > 0.5 {
			t.Errorf("%s: MeasureLUFSInterleaved %.2f, ffmpeg %.1f", c.name, ownIn, inI)
		}
		if math.Abs(outI-LoudnessTargetLUFS) > 2 {
			t.Errorf("%s: output %.1f LUFS, want %.0f ± 2", c.name, outI, LoudnessTargetLUFS)
		}
		if outTP > -0.5 {
			t.Errorf("%s: output true peak %.1f dBTP, want <= -0.5", c.name, outTP)
		}
	}
}

var (
	ebuI  = regexp.MustCompile(`I:\s+(-?[\d.]+) LUFS`)
	ebuTP = regexp.MustCompile(`True peak:\s+Peak:\s+(-?[\d.]+|-inf) dBFS`)
)

func ebur128(t *testing.T, ffmpeg, path string) (integrated, truePeak float64) {
	t.Helper()
	out, err := exec.Command(ffmpeg, "-hide_banner", "-nostats", "-i", path, "-af", "ebur128=peak=true", "-f", "null", "-").CombinedOutput()
	if err != nil {
		t.Fatalf("ffmpeg: %v\n%s", err, out)
	}
	_, summary, ok := strings.Cut(string(out), "Summary:")
	i, tp := ebuI.FindStringSubmatch(summary), ebuTP.FindStringSubmatch(summary)
	if !ok || i == nil || tp == nil {
		t.Fatalf("no ebur128 summary in:\n%s", out)
	}
	integrated, _ = strconv.ParseFloat(i[1], 64)
	truePeak, _ = strconv.ParseFloat(tp[1], 64)
	return integrated, truePeak
}

// writeFloatWAV writes 48 kHz stereo float32 PCM as a WAVE_FORMAT_IEEE_FLOAT file.
func writeFloatWAV(t *testing.T, path string, pcm []float32) {
	t.Helper()
	const channels = 2
	data := uint32(len(pcm) * 4)
	b := make([]byte, 0, 44+data)
	b = append(b, "RIFF"...)
	b = binary.LittleEndian.AppendUint32(b, 36+data)
	b = append(b, "WAVEfmt "...)
	b = binary.LittleEndian.AppendUint32(b, 16)
	b = binary.LittleEndian.AppendUint16(b, 3) // IEEE float
	b = binary.LittleEndian.AppendUint16(b, channels)
	b = binary.LittleEndian.AppendUint32(b, testRate)
	b = binary.LittleEndian.AppendUint32(b, testRate*channels*4)
	b = binary.LittleEndian.AppendUint16(b, channels*4)
	b = binary.LittleEndian.AppendUint16(b, 32)
	b = append(b, "data"...)
	b = binary.LittleEndian.AppendUint32(b, data)
	for _, v := range pcm {
		b = binary.LittleEndian.AppendUint32(b, math.Float32bits(v))
	}
	if err := os.WriteFile(path, b, 0o644); err != nil {
		t.Fatal(err)
	}
}

func BenchmarkLoudnessProcess(b *testing.B) {
	p := NewLoudnessProcessor()
	p.Reset(testRate, 2, LoudnessMeta{})
	src := sine(dbToLinear(-6), 4096, 0)
	s := [][]float32{make([]float32, 4096), make([]float32, 4096)}
	b.ReportAllocs()
	for b.Loop() {
		copy(s[0], src[0])
		copy(s[1], src[1])
		p.ProcessNonInterleaved(s, 4096)
	}
}
