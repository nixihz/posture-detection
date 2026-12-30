package posture

import "time"

type Face struct {
	Width float64
	Y     float64
}

type State int

const (
	Absent State = iota
	Normal
	TooClose
	HeadLow
	Calibrating
	Leaning
	Slouch
	Insufficient
	NeedsCalibration
	MultiplePeople
	ReleaseHand
	ForwardRisk
)

type Result struct {
	View    View
	State   State
	Elapsed time.Duration
	Alert   bool
	Saved   bool
}

type Monitor struct {
	delay, interval            time.Duration
	baseline                   Face
	previous, since, lastAlert time.Time
	state                      State
	collecting                 bool
	widths, heights            []float64
}

func New(delay, interval time.Duration) *Monitor {
	return &Monitor{delay: delay, interval: interval, baseline: Face{Width: 0.28, Y: 0.46}}
}

func (m *Monitor) SetDelay(delay time.Duration) {
	m.delay = delay
}

func (m *Monitor) Restore(f Face) {
	if f.valid() {
		m.baseline = f
	}
}

func (m *Monitor) Baseline() Face { return m.baseline }

func (f Face) valid() bool { return f.Width > 0 && f.Width <= 1 && f.Y > 0 && f.Y < 1 }

func (m *Monitor) Calibrate() {
	m.Reset()
	m.collecting = true
}

func (m *Monitor) Reset() {
	m.collecting = false
	m.state = Absent
	m.widths = nil
	m.heights = nil
}

func (m *Monitor) Observe(now time.Time, f Face) Result {
	// 休眠、断流和相机重连期间不能累计异常时长。
	if now.Sub(m.previous) > 2*time.Second || now.Before(m.previous) {
		m.state = Absent
	}
	m.previous = now
	if m.collecting {
		if !f.valid() {
			m.state = Absent
			return Result{State: Absent}
		}
		if m.state != Calibrating {
			m.since = now
			m.widths = nil
			m.heights = nil
			m.state = Calibrating
		}
		m.widths = append(m.widths, f.Width)
		m.heights = append(m.heights, f.Y)
		if elapsed := now.Sub(m.since); elapsed < 3*time.Second || len(m.widths) < 6 {
			return Result{State: Calibrating, Elapsed: elapsed}
		}
		// 取中位数，避免单帧误检改变日后的提醒阈值。
		m.baseline = Face{Width: middle(m.widths), Y: middle(m.heights)}
		m.Reset()
		return Result{State: Normal, Saved: true}
	}
	state := Normal
	switch {
	case !f.valid():
		state = Absent
	case f.Width > m.baseline.Width*1.25:
		state = TooClose
	case f.Y > m.baseline.Y+0.10:
		state = HeadLow
	}
	return m.evaluate(now, state, state)
}

func (state State) abnormal() bool {
	return state == TooClose || state == HeadLow || state == Leaning || state == Slouch || state == ForwardRisk
}

func (m *Monitor) evaluate(now time.Time, state, current State) Result {
	if state.abnormal() && !m.state.abnormal() {
		m.since = now
	}
	m.state = state
	r := Result{State: state}
	if state.abnormal() {
		r.Elapsed = now.Sub(m.since)
		if current.abnormal() && r.Elapsed >= m.delay && (m.lastAlert.IsZero() || now.Sub(m.lastAlert) >= m.interval) {
			r.State = current
			r.Alert = true
			m.lastAlert = now
		}
	}
	return r
}
