package posture

import (
	"math"
	"slices"
	"time"
)

type Point struct{ X, Y float64 }

type Frame struct {
	Nose, Ear, Shoulder, Hip Point
	ShoulderSpan             float64
	HipSpan                  float64
	Face                     Face
	FaceX, Yaw               float64 // 画面横向比例、偏航角（弧度）
	Pitch                    float64
	Frontal                  bool
	Multiple                 bool
	Hand                     Hand
}

type View int

const (
	Unknown View = iota
	Front
	Side
	CloseUp
)

type Angles struct {
	Head, Torso, Neck float64
}

type Standard struct {
	Front, Side                              Angles
	HasFront, HasSide                        bool
	CloseX, CloseWidth, CloseYaw, ClosePitch float64
}

type Tracker struct {
	*Monitor
	Standard     Standard
	view         View
	samples      []Angles
	faceXs, yaws []float64
	recent       [2]State
	count        int
	gesture      gesture
}

func NewTracker(delay, interval time.Duration) *Tracker {
	return &Tracker{Monitor: New(delay, interval)}
}

func (t *Tracker) Reset() {
	t.Monitor.Reset()
	t.gesture.reset()
	t.samples = nil
	t.faceXs, t.yaws = nil, nil
	t.count = 0
	t.view = Unknown
}

func (t *Tracker) Calibrate() {
	t.Reset()
	t.collecting = true
}

func (p Point) valid() bool { return p.X > 0 && p.Y > 0 && p.X < 1e5 && p.Y < 1e5 }

func (f Frame) measure() (View, Angles) {
	if f.Multiple {
		return Unknown, Angles{}
	}
	height := f.Hip.Y - f.Shoulder.Y
	narrow := f.ShoulderSpan >= 0 && f.ShoulderSpan <= height*0.42
	// 斜侧近景没有髋部参照，不使用完整侧面的躯干角度标准。
	if !f.Hip.valid() && f.Face.valid() && f.FaceX > 0 && f.FaceX < 1 &&
		math.Abs(f.Yaw) >= .30 && math.Abs(f.Yaw) <= 1.35 && math.Abs(f.Pitch) <= 90 {
		return CloseUp, Angles{Head: f.Pitch}
	}
	// 远侧肩被遮挡时，只有双髋投影也足够窄才接受侧面机位。
	if f.ShoulderSpan == -1 && !f.Frontal {
		narrow = f.HipSpan > 0 && f.HipSpan <= height*0.30
	}
	// 侧身看向相机时，优先依据肩髋关系，不把转头当作机位变化。
	if f.Frontal && f.Face.valid() && math.Abs(f.Pitch) <= 90 &&
		!(f.Hip.valid() && f.Shoulder.valid() && narrow) {
		return Front, Angles{Head: f.Pitch}
	}
	if !f.Nose.valid() || !f.Ear.valid() || !f.Shoulder.valid() || !f.Hip.valid() {
		return Unknown, Angles{}
	}
	dx := f.Nose.X - f.Ear.X
	if height < 60 || !narrow ||
		math.Abs(dx) < height*0.06 || f.Shoulder.Y-f.Ear.Y < height*0.10 {
		return Unknown, Angles{}
	}
	// 以鼻尖相对耳朵的方向为前方，左右机位共用一套规则。
	forward := math.Copysign(1, dx)
	angle := func(x, y float64) float64 { return math.Atan2(x, y) * 180 / math.Pi }
	torso := angle(forward*(f.Shoulder.X-f.Hip.X), height)
	neck := angle(forward*(f.Ear.X-f.Shoulder.X), f.Shoulder.Y-f.Ear.Y)
	return Side, Angles{Head: angle(f.Nose.Y-f.Ear.Y, math.Abs(dx)), Torso: torso, Neck: neck - torso}
}

func (t *Tracker) Track(now time.Time, f Frame) Result {
	view, a := f.measure()
	gap := now.Sub(t.previous) > 2*time.Second || now.Before(t.previous)
	if t.gesture.target != Unknown && (gap || view != Unknown && view != t.gesture.target) {
		t.Reset()
	}
	if view != t.view || gap {
		t.state = Absent
		target := t.gesture.target
		t.gesture.reset()
		t.gesture.target = target
		t.samples = nil
		t.count = 0
	}
	t.previous = now
	t.view = view
	if view == Unknown {
		t.state = Absent
		if f.Multiple {
			return Result{State: MultiplePeople}
		}
		if f.Face.valid() || f.Shoulder.valid() || f.Nose.valid() || f.Hip.valid() || f.Ear.valid() {
			return Result{State: Insufficient}
		}
		return Result{State: Absent}
	}
	if t.handleGesture(now, f.Hand, view) {
		return Result{State: ReleaseHand, View: view}
	}
	if t.collecting {
		if t.gesture.target != Unknown && f.Hand != NoHand {
			t.state = Absent
			return Result{State: ReleaseHand, View: view}
		}
		if t.state != Calibrating {
			t.since = now
			t.state = Calibrating
			t.samples = nil
			t.faceXs, t.yaws = nil, nil
			t.widths = nil
			t.heights = nil
		}
		t.samples = append(t.samples, a)
		t.widths = append(t.widths, f.Face.Width)
		t.heights = append(t.heights, f.Face.Y)
		if view == CloseUp {
			t.faceXs = append(t.faceXs, f.FaceX)
			t.yaws = append(t.yaws, f.Yaw)
		}
		if now.Sub(t.since) < 3*time.Second || len(t.samples) < 6 {
			return Result{State: Calibrating, View: view, Elapsed: now.Sub(t.since)}
		}
		median := func(field func(Angles) float64) float64 {
			values := make([]float64, len(t.samples))
			for i, s := range t.samples {
				values[i] = field(s)
			}
			return middle(values)
		}
		base := Angles{
			Head:  median(func(s Angles) float64 { return s.Head }),
			Torso: median(func(s Angles) float64 { return s.Torso }),
			Neck:  median(func(s Angles) float64 { return s.Neck }),
		}
		if view == CloseUp {
			t.Standard.CloseX, t.Standard.CloseWidth = middle(t.faceXs), middle(t.widths)
			t.Standard.CloseYaw, t.Standard.ClosePitch = middle(t.yaws), base.Head
		} else if view == Side {
			t.Standard.Side = base
			t.Standard.HasSide = true
		} else {
			t.Standard.Front = base
			t.Standard.HasFront = true
			t.baseline = Face{Width: middle(t.widths), Y: middle(t.heights)}
		}
		t.Reset()
		return Result{State: Normal, View: view, Saved: true}
	}
	state := Normal
	const facePitchLimit = 9 // Vision 俯角相对个人坐直基准的变化（度）
	if view == CloseUp {
		base := t.Standard
		// 同时要求沿视线移动、脸框变大，避免仅横移就提醒。
		forward := (f.FaceX - base.CloseX) * math.Copysign(1, base.CloseYaw)
		switch {
		case base.CloseWidth <= 0:
			state = NeedsCalibration
		case math.Abs(f.Yaw-base.CloseYaw) > .40:
			t.state, t.count = Absent, 0
			return Result{View: view, State: Insufficient}
		case a.Head-base.ClosePitch > facePitchLimit:
			state = HeadLow
		case forward > base.CloseWidth*.15 && f.Face.Width > base.CloseWidth*1.06:
			state = ForwardRisk
		}
	} else if view == Side {
		base := t.Standard.Side
		switch {
		case !t.Standard.HasSide:
			state = NeedsCalibration
		case a.Neck-base.Neck > 12:
			state = Slouch
		case a.Torso-base.Torso > 15:
			state = Leaning
		case a.Head-base.Head > 20:
			state = HeadLow
		}
	} else {
		switch {
		case !t.Standard.HasFront:
			state = NeedsCalibration
		case a.Head-t.Standard.Front.Head > facePitchLimit:
			state = HeadLow
		case f.Face.Width > t.baseline.Width*1.25:
			state = TooClose
		}
	}
	// 一帧关键点跳动不应打断持续异常。缺失或换机位时立即清空历史。
	filtered := state
	if t.count == 2 && t.recent[0] == t.recent[1] {
		filtered = t.recent[1]
	}
	t.recent[0], t.recent[1] = t.recent[1], state
	if t.count < 2 {
		t.count++
	}
	// 计时沿用过滤后的状态，提醒用当前画面，避免恢复正常后仍提示旧异常。
	r := t.evaluate(now, filtered, state)
	r.View = view
	return r
}

func middle(values []float64) float64 {
	slices.Sort(values)
	return values[len(values)/2]
}
