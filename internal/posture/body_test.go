package posture

import (
	"testing"
	"time"
)

func profile() Frame {
	return Frame{Nose: Point{230, 100}, Ear: Point{180, 100}, Shoulder: Point{180, 200}, Hip: Point{180, 400}, ShoulderSpan: 40}
}

func calibrated(t *testing.T, f Frame) *Tracker {
	t.Helper()
	m := NewTracker(15*time.Second, 30*time.Second)
	m.Calibrate()
	for i := 0; i <= 15; i++ {
		r := m.Track(time.Unix(10, 0).Add(time.Duration(i)*200*time.Millisecond), f)
		if r.Saved != (i == 15) || r.Alert {
			t.Fatalf("校准第 %d 帧 %+v", i, r)
		}
	}
	return m
}

func TestProfileDistinguishesHeadTorsoAndSlouch(t *testing.T) {
	for _, tc := range []struct {
		name                string
		nose, ear, shoulder Point
		want                State
	}{
		{"低头", Point{220, 130}, Point{180, 100}, Point{180, 200}, HeadLow},
		{"整体前倾", Point{335, 120}, Point{285, 120}, Point{250, 210}, Leaning},
		{"含胸风险", Point{280, 130}, Point{230, 130}, Point{180, 200}, Slouch},
		{"向后靠", Point{125, 120}, Point{75, 120}, Point{110, 210}, Normal},
	} {
		t.Run(tc.name, func(t *testing.T) {
			m := calibrated(t, profile())
			f := profile()
			f.Nose, f.Ear, f.Shoulder = tc.nose, tc.ear, tc.shoulder
			for i := 0; i <= 15; i++ {
				r := m.Track(time.Unix(14+int64(i), 0), f)
				if r.State != tc.want || r.Alert != (i == 15 && tc.want != Normal) {
					t.Fatalf("第 %d 秒 %+v", i, r)
				}
			}
		})
	}
}

func TestProfileLevelHeadForward(t *testing.T) {
	f := profile()
	f.Nose.X += 30
	f.Ear.X += 30
	m := calibrated(t, f)
	f.Nose.X += 30
	f.Ear.X += 30
	for i := 0; i <= 15; i++ {
		r := m.Track(time.Unix(14+int64(i), 0), f)
		if r.State != Slouch || r.Alert != (i == 15) {
			t.Fatalf("平视向前伸脖子第 %d 秒 %+v", i, r)
		}
	}
}

func TestProfileWithFarShoulderHidden(t *testing.T) {
	f := profile()
	f.ShoulderSpan = -1
	f.HipSpan = 25
	m := calibrated(t, f)
	f.Nose.X += 10
	f.Ear.X += 10
	if r := m.Track(time.Unix(14, 0), f); r.View != Side || r.State != Normal {
		t.Fatal(r)
	}
	f.HipSpan = 120
	if r := m.Track(time.Unix(15, 0), f); r.State != Insufficient {
		t.Fatal(r)
	}
}

func TestProfileMirroringAndMissingEvidence(t *testing.T) {
	m := calibrated(t, profile())
	f := profile()
	f.Nose = Point{335, 120}
	f.Ear = Point{285, 120}
	f.Shoulder = Point{250, 210}
	for _, p := range []*Point{&f.Nose, &f.Ear, &f.Shoulder, &f.Hip} {
		p.X = 640 - p.X
	}
	for sec := 0; sec <= 30; sec++ {
		sample := f
		want := Leaning
		switch sec {
		case 12:
			sample.Hip = Point{}
			want = Insufficient
		case 14:
			sample.ShoulderSpan = 170
			want = Insufficient
		case 16:
			sample.Multiple = true
			want = MultiplePeople
		}
		got := m.Track(time.Unix(14+int64(sec), 0), sample)
		if got.State != want || got.Alert {
			t.Fatalf("第 %d 秒 %+v", sec, got)
		}
	}
}

func TestLookingDownAtDesk(t *testing.T) {
	for _, yaw := range []float64{0, -.45} {
		f := Frame{Face: Face{Width: .17, Y: .53}, FaceX: .44, Yaw: yaw, Frontal: true, Pitch: 1.2}
		m := calibrated(t, f)
		f.Pitch = 6
		if r := m.Track(time.Unix(14, 0), f); r.State != Normal {
			t.Fatal(r)
		}
		f.Pitch = 11
		if r := m.Track(time.Unix(15, 0), f); r.State != HeadLow {
			t.Fatal(r)
		}
	}
}

func TestObliqueCloseUp(t *testing.T) {
	for _, sign := range []float64{-1, 1} {
		f := Frame{Face: Face{Width: .18, Y: .55}, FaceX: .5, Yaw: sign * .65}
		m := calibrated(t, f)
		if m.Standard.HasFront || m.Standard.HasSide {
			t.Fatal("近景不能覆盖正面或侧面标准")
		}
		f.FaceX += sign * .05
		f.Face.Width = .207
		turn := f
		turn.Yaw = sign * 1.1
		if r := m.Track(time.Unix(13, 0), turn); r.State != Insufficient {
			t.Fatal(r)
		}
		for i := 0; i <= 15; i++ {
			r := m.Track(time.Unix(14+int64(i), 0), f)
			if r.View != CloseUp || r.State != ForwardRisk || r.Alert != (i == 15) {
				t.Fatal(i, r)
			}
		}
	}
}

func TestFrontalPitchAndIndependentCalibration(t *testing.T) {
	f := Frame{Frontal: true, Face: Face{Width: 0.24, Y: 0.4}, Pitch: 5}
	m := calibrated(t, f)
	f.Face.Y = 0.65
	if got := m.Track(time.Unix(14, 0), f); got.State != Normal {
		t.Fatalf("平移不应判低头 %+v", got)
	}
	f.Pitch = 30
	if got := m.Track(time.Unix(15, 0), f); got.State != HeadLow {
		t.Fatal(got)
	}
	if got := m.Track(time.Unix(16, 0), profile()); got.State != NeedsCalibration {
		t.Fatal(got)
	}
	m.Calibrate()
	for i := 0; i <= 15; i++ {
		m.Track(time.Unix(17, 0).Add(time.Duration(i)*200*time.Millisecond), profile())
	}
	if got := m.Track(time.Unix(21, 0), f); got.State != HeadLow {
		t.Fatal(got)
	}
}

func TestCalibrationCannotMixViews(t *testing.T) {
	m := NewTracker(15*time.Second, 30*time.Second)
	m.Calibrate()
	for i := 0; i < 27; i++ {
		f := profile()
		if i < 10 {
			f = Frame{Frontal: true, Pitch: 10, Face: Face{Width: 0.2, Y: 0.5}}
		}
		if i == 10 {
			f = Frame{}
		}
		r := m.Track(time.Unix(20, 0).Add(time.Duration(i)*200*time.Millisecond), f)
		if r.Saved != (i == 26) || r.Alert {
			t.Fatal(i, r)
		}
	}
	if m.Standard.HasFront || !m.Standard.HasSide {
		t.Fatal(m.Standard)
	}
}

func TestProfileJitterDoesNotCancelSustainedLean(t *testing.T) {
	m := calibrated(t, profile())
	f := profile()
	f.Nose, f.Ear, f.Shoulder = Point{335, 120}, Point{285, 120}, Point{250, 210}
	for i := 0; i <= 75; i++ {
		sample := f
		if i == 40 {
			sample = profile()
		}
		got := m.Track(time.Unix(14, 0).Add(time.Duration(i)*200*time.Millisecond), sample)
		if got.State != Leaning || got.Alert != (i == 75) {
			t.Fatalf("第 %d 帧 %+v", i, got)
		}
	}
}

func TestProfileMissingJointsNeverBecomeNormal(t *testing.T) {
	m := calibrated(t, profile())
	f := profile()
	f.Ear = Point{}
	if r := m.Track(time.Unix(14, 0), f); r.State != Insufficient || r.Alert {
		t.Fatal(r)
	}
	f = profile()
	f.ShoulderSpan = -1
	if r := m.Track(time.Unix(15, 0), f); r.State != Insufficient {
		t.Fatal(r)
	}
}

func TestContinuousWarningAcrossPostures(t *testing.T) {
	monitor := calibrated(t, profile())
	low := profile()
	low.Nose = Point{220, 130}
	leaning := profile()
	leaning.Nose, leaning.Ear, leaning.Shoulder = Point{335, 120}, Point{285, 120}, Point{250, 210}
	for second := 0; second <= 51; second++ {
		frame := low
		switch {
		case second >= 46 && second <= 48:
			frame = profile()
		case second >= 10 && second < 45:
			frame = leaning
		}
		result := monitor.Track(time.Unix(14+int64(second), 0), frame)
		if result.Alert != (second == 15 || second == 45) {
			t.Fatalf("第 %d 秒提醒时间错误 %+v", second, result)
		}
		switch second {
		case 15:
			if result.State != Leaning || result.Elapsed != 15*time.Second {
				t.Fatal(result)
			}
		case 45:
			if result.State != HeadLow || result.Elapsed != 45*time.Second {
				t.Fatal(result)
			}
		case 47:
			if result.State != Normal || result.Elapsed != 0 {
				t.Fatal(result)
			}
		case 50:
			if result.State != HeadLow || result.Elapsed != 0 {
				t.Fatal(result)
			}
		case 51:
			if result.Elapsed != time.Second {
				t.Fatal(result)
			}
		}
	}
}

func TestRecoveryAtAlertBoundary(t *testing.T) {
	m := calibrated(t, profile())
	low := profile()
	low.Nose = Point{220, 130}
	for i := 0; i <= 16; i++ {
		f := low
		if i >= 15 {
			f = profile()
		}
		r := m.Track(time.Unix(14+int64(i), 0), f)
		if r.Alert || (i == 16 && r.State != Normal) {
			t.Fatal(i, r)
		}
	}
}
