package main

/*
enum { PostureMaxDelay = 60, PostureDefaultDelay = 15 };
typedef struct { double x,y; } PostureJoint;
typedef struct {
 PostureJoint nose,ear,shoulder,hip;
 double span,hipSpan,width,y,pitch,faceX,yaw;
 int frontal,multiple,hand;
} BodyFrame;
typedef struct {
 double frontPitch, width, y, sideHead, sideTorso, sideNeck;
 int hasFront, hasSide;
 double closeX, closeWidth, closeYaw, closePitch;
} Calibration;
typedef struct {
 int state, view, elapsed, alert, saved;
} PostureResult;
*/
import "C"
import (
	"fmt"
	"time"

	"posture-detector/internal/config"
	"posture-detector/internal/posture"
)

// 主线程串行处理校准、暂停和检测结果，避免旧帧覆盖新状态。
var tracker *posture.Tracker

//export PostureInit
func PostureInit(path *C.char, enabled *C.int) C.int {
	cfg, err := config.Read(C.GoString(path))
	if err != nil {
		fmt.Println(err)
		return 0
	}
	delay := cfg.Notification.Delay
	if delay > C.PostureMaxDelay {
		delay = C.PostureDefaultDelay
	}
	tracker = posture.NewTracker(time.Duration(delay)*time.Second, time.Duration(cfg.Notification.Interval)*time.Second)
	*enabled = 0
	if cfg.Notification.Enable {
		*enabled = 1
	}
	return C.int(delay)
}

//export PostureSetDelay
func PostureSetDelay(seconds C.int) {
	if tracker != nil && seconds > 0 && seconds <= C.PostureMaxDelay {
		tracker.SetDelay(time.Duration(seconds) * time.Second)
	}
}

//export PostureRestore
func PostureRestore(c C.Calibration) {
	tracker.Restore(posture.Face{Width: float64(c.width), Y: float64(c.y)})
	tracker.Standard = posture.Standard{
		HasFront: c.hasFront != 0, HasSide: c.hasSide != 0,
		CloseX: float64(c.closeX), CloseWidth: float64(c.closeWidth),
		CloseYaw: float64(c.closeYaw), ClosePitch: float64(c.closePitch),
		Front: posture.Angles{Head: float64(c.frontPitch)},
		Side:  posture.Angles{Head: float64(c.sideHead), Torso: float64(c.sideTorso), Neck: float64(c.sideNeck)},
	}
}

//export PostureStandard
func PostureStandard() C.Calibration {
	s := tracker.Standard
	f := tracker.Baseline()
	c := C.Calibration{frontPitch: C.double(s.Front.Head), width: C.double(f.Width), y: C.double(f.Y), sideHead: C.double(s.Side.Head), sideTorso: C.double(s.Side.Torso), sideNeck: C.double(s.Side.Neck)}
	c.closeX, c.closeWidth = C.double(s.CloseX), C.double(s.CloseWidth)
	c.closeYaw, c.closePitch = C.double(s.CloseYaw), C.double(s.ClosePitch)
	if s.HasFront {
		c.hasFront = 1
	}
	if s.HasSide {
		c.hasSide = 1
	}
	return c
}

//export PostureCalibrate
func PostureCalibrate() { tracker.Calibrate() }

//export PostureReset
func PostureReset() { tracker.Reset() }

func joint(p C.PostureJoint) posture.Point { return posture.Point{X: float64(p.x), Y: float64(p.y)} }

//export PostureObserve
func PostureObserve(f C.BodyFrame) C.PostureResult {
	r := tracker.Track(time.Now(), posture.Frame{
		Nose: joint(f.nose), Ear: joint(f.ear), Shoulder: joint(f.shoulder), Hip: joint(f.hip),
		ShoulderSpan: float64(f.span), HipSpan: float64(f.hipSpan),
		FaceX: float64(f.faceX), Yaw: float64(f.yaw),
		Face:  posture.Face{Width: float64(f.width), Y: float64(f.y)},
		Pitch: float64(f.pitch), Frontal: f.frontal != 0, Multiple: f.multiple != 0, Hand: posture.Hand(f.hand),
	})
	out := C.PostureResult{state: C.int(r.State), view: C.int(r.View), elapsed: C.int(r.Elapsed / time.Second)}
	if r.Alert {
		out.alert = 1
	}
	if r.Saved {
		out.saved = 1
	}
	return out
}
func main() {}
