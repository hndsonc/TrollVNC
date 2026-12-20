package main

/*
#include "../bridge.h"
*/
import "C"

import (
	"math"
	"sync"
	"time"

	"github.com/nekohasekai/open-screen-sharing/internal/rfb"
)

// inputMapper translates Apple RFB viewer events into touch sets for the
// ObjC side. Semantics follow Open Screen Sharing's deviceserver touch
// mapper: left button = finger, right button = long-press finger, wheel and
// continuous scroll = drag finger, magnify/rotate = two-finger pinch.
type inputMapper struct {
	b *bridge

	mu     sync.Mutex
	finger *fingerState
	scroll *scrollState
	pinch  *pinchState
}

type point struct{ x, y float64 } // framebuffer pixels

type fingerState struct {
	button uint8
	at     point
	downAt time.Time
}

type scrollState struct {
	start point
	at    point
}

type pinchState struct {
	center point
	radius float64
	scale  float64
	angle  float64 // degrees
	kinds  map[rfb.GestureKind]bool
}

func newInputMapper(b *bridge) *inputMapper { return &inputMapper{b: b} }

func (m *inputMapper) geometry() (width, height, scale float64) {
	m.b.mu.Lock()
	defer m.b.mu.Unlock()
	return float64(m.b.screen.Width), float64(m.b.screen.Height), m.b.screen.Scale
}

// emit sends the full touch set to ObjC. ended points are included once with
// phase Ended so the ObjC side can lift exactly those fingers.
func (m *inputMapper) emit(active []point, ended []point) {
	width, height, _ := m.geometry()
	if width <= 1 || height <= 1 {
		return
	}
	touches := make([]C.TVAppleTouch, 0, len(active)+len(ended))
	for i, at := range active {
		phase := C.int(C.TVAppleTouchMoved)
		touches = append(touches, C.TVAppleTouch{
			id: C.int32_t(i), phase: phase,
			x: C.double(clamp01(at.x / (width - 1))),
			y: C.double(clamp01(at.y / (height - 1))),
		})
	}
	for i, at := range ended {
		touches = append(touches, C.TVAppleTouch{
			id: C.int32_t(len(active) + i), phase: C.TVAppleTouchEnded,
			x: C.double(clamp01(at.x / (width - 1))),
			y: C.double(clamp01(at.y / (height - 1))),
		})
	}
	m.b.mu.Lock()
	cb := m.b.callbacks
	m.b.mu.Unlock()
	if len(touches) == 0 {
		C.tv_call_touches(cb, nil, 0)
		return
	}
	C.tv_call_touches(cb, &touches[0], C.int(len(touches)))
}

func clamp01(v float64) float64 { return min(max(v, 0), 1) }
func clamp(v, low, high float64) float64 {
	return min(max(v, low), high)
}

func (m *inputMapper) reset() {
	m.mu.Lock()
	had := m.finger != nil || m.scroll != nil || m.pinch != nil
	m.finger, m.scroll, m.pinch = nil, nil, nil
	m.mu.Unlock()
	if had {
		m.emit(nil, nil)
	}
}

func (m *inputMapper) handle(event rfb.ViewerEvent) {
	switch event := event.(type) {
	case rfb.ViewerPointer:
		m.pointer(event)
	case rfb.ViewerScroll:
		m.scrollEvent(event)
	case rfb.ViewerGesture:
		m.gesture(event)
	case rfb.ViewerKey:
		m.b.mu.Lock()
		cb := m.b.callbacks
		m.b.mu.Unlock()
		down := C.int(0)
		if event.Down {
			down = 1
		}
		C.tv_call_key(cb, C.uint32_t(event.Keysym), down)
	case rfb.ViewerSystemCommand:
		m.b.mu.Lock()
		cb := m.b.callbacks
		m.b.mu.Unlock()
		C.tv_call_system_command(cb, C.uint32_t(event.Command))
	}
}

func (m *inputMapper) pointer(event rfb.ViewerPointer) {
	at := point{float64(event.X), float64(event.Y)}
	held := event.Buttons & (rfb.ButtonLeft | rfb.ButtonRight)

	m.mu.Lock()
	switch {
	case m.finger == nil:
		if held == 0 {
			m.mu.Unlock()
			return
		}
		m.scroll, m.pinch = nil, nil
		button := uint8(rfb.ButtonLeft)
		if held&rfb.ButtonLeft == 0 {
			button = rfb.ButtonRight
		}
		m.finger = &fingerState{button: button, at: at, downAt: time.Now()}
		m.mu.Unlock()
		m.emit([]point{at}, nil)
	case held&m.finger.button != 0:
		if at == m.finger.at {
			m.mu.Unlock()
			return
		}
		m.finger.at = at
		m.mu.Unlock()
		m.emit([]point{at}, nil)
	default:
		finger := m.finger
		m.finger = nil
		m.mu.Unlock()
		if finger.button == rfb.ButtonRight {
			// Right button = long press: hold until 650 ms total.
			if wait := 650*time.Millisecond - time.Since(finger.downAt); wait > 0 {
				time.Sleep(wait)
			}
		}
		m.emit(nil, []point{at})
	}
}

func (m *inputMapper) inset() (left, top, right, bottom float64) {
	width, height, scale := m.geometry()
	margin := 24 * scale
	left, top = margin, margin
	right, bottom = width-1-margin, height-1-margin
	if right < left {
		left, right = 0, width-1
	}
	if bottom < top {
		top, bottom = 0, height-1
	}
	return
}

func (m *inputMapper) scrollEvent(event rfb.ViewerScroll) {
	if event.Continuous {
		m.continuousScroll(event)
		return
	}
	// Discrete wheel: one short drag per event, in a goroutine so the
	// event loop is not blocked by the drag timing.
	go m.wheelDrag(event)
}

func (m *inputMapper) wheelDrag(event rfb.ViewerScroll) {
	_, _, scale := m.geometry()
	dx, dy := event.DeltaX*4*scale, event.DeltaY*4*scale
	length := math.Hypot(dx, dy)
	if length == 0 {
		return
	}
	total := length + 10*scale
	ux, uy := dx/length, dy/length
	left, top, right, bottom := m.inset()
	start := point{clamp(float64(event.X), left, right), clamp(float64(event.Y), top, bottom)}
	// Fit the drag inside the inset by shifting the start point.
	if ux > 0 {
		start.x = min(start.x, right-ux*total)
	} else if ux < 0 {
		start.x = max(start.x, left-ux*total)
	}
	if uy > 0 {
		start.y = min(start.y, bottom-uy*total)
	} else if uy < 0 {
		start.y = max(start.y, top-uy*total)
	}
	start.x = clamp(start.x, left, right)
	start.y = clamp(start.y, top, bottom)
	end := point{clamp(start.x+ux*total, left, right), clamp(start.y+uy*total, top, bottom)}
	m.drag(start, end, 6, 10*time.Millisecond, 40*time.Millisecond)
}

func (m *inputMapper) continuousScroll(event rfb.ViewerScroll) {
	left, top, right, bottom := m.inset()
	m.mu.Lock()
	if m.finger != nil || m.pinch != nil {
		m.mu.Unlock()
		return
	}
	if event.Phase&(rfb.PhaseEnded|rfb.PhaseCancelled) != 0 {
		scroll := m.scroll
		m.scroll = nil
		m.mu.Unlock()
		if scroll != nil {
			m.emit(nil, []point{scroll.at})
		}
		return
	}
	if event.Phase&(rfb.PhaseBegan|rfb.PhaseChanged) == 0 {
		m.mu.Unlock()
		return
	}
	if m.scroll == nil {
		start := point{clamp(float64(event.X), left, right), clamp(float64(event.Y), top, bottom)}
		m.scroll = &scrollState{start: start, at: start}
		m.mu.Unlock()
		m.emit([]point{start}, nil)
		return
	}
	_, _, scale := m.geometry()
	density := 1.0
	if scale > 1 {
		density = 2
	}
	next := point{m.scroll.at.x + event.DeltaX*density, m.scroll.at.y + event.DeltaY*density}
	clamped := point{clamp(next.x, left, right), clamp(next.y, top, bottom)}
	m.scroll.at = clamped
	start := m.scroll.start
	m.mu.Unlock()
	m.emit([]point{clamped}, nil)
	if clamped != next {
		// Hit the edge: lift and restart from the anchor so scrolling can
		// continue in the same gesture.
		m.emit(nil, []point{clamped})
		m.mu.Lock()
		if m.scroll != nil {
			m.scroll.at = start
		}
		m.mu.Unlock()
		m.emit([]point{start}, nil)
	}
}

func (m *inputMapper) drag(from, to point, steps int, step, hold time.Duration) {
	m.mu.Lock()
	if m.finger != nil || m.pinch != nil {
		m.mu.Unlock()
		return
	}
	m.mu.Unlock()
	m.emit([]point{from}, nil)
	for i := 1; i <= steps; i++ {
		time.Sleep(step)
		fraction := float64(i) / float64(steps)
		m.emit([]point{{from.x + (to.x-from.x)*fraction, from.y + (to.y-from.y)*fraction}}, nil)
	}
	if hold > 0 {
		time.Sleep(hold)
	}
	m.emit(nil, []point{to})
}

func (m *inputMapper) tap(at point, hold time.Duration) {
	m.emit([]point{at}, nil)
	time.Sleep(hold)
	m.emit(nil, []point{at})
}

func (m *inputMapper) gesture(event rfb.ViewerGesture) {
	switch event.Kind {
	case rfb.GestureKindEnd:
		m.mu.Lock()
		had := m.pinch != nil
		m.pinch = nil
		m.mu.Unlock()
		if had {
			m.emit(nil, nil)
		}
		return
	case rfb.GestureKindMagnify, rfb.GestureKindRotate:
		m.pinchGesture(event)
		return
	}
	m.mu.Lock()
	busy := m.finger != nil || m.scroll != nil || m.pinch != nil
	m.mu.Unlock()
	if busy {
		return
	}
	at := point{float64(event.X), float64(event.Y)}
	width, height, _ := m.geometry()
	switch event.Kind {
	case rfb.GestureKindSmartMagnify:
		go func() {
			m.tap(at, 40*time.Millisecond)
			time.Sleep(80 * time.Millisecond)
			m.tap(at, 40*time.Millisecond)
		}()
	case rfb.GestureKindLookup:
		go m.tap(at, 700*time.Millisecond)
	case rfb.GestureKindSwipe:
		y := clamp(at.y, 0, height-1)
		switch event.Direction {
		case rfb.SwipeBack:
			go m.drag(point{0, y}, point{(width - 1) * 0.4, y}, 10, 12*time.Millisecond, 0)
		case rfb.SwipeForward:
			go m.drag(point{width - 1, y}, point{(width - 1) * 0.6, y}, 10, 12*time.Millisecond, 0)
		case rfb.SwipeUp:
			x := clamp(at.x, 0, width-1)
			go m.drag(point{x, height - 1}, point{x, (height - 1) * 0.6}, 10, 12*time.Millisecond, 0)
		case rfb.SwipeDown:
			x := clamp(at.x, 0, width-1)
			go m.drag(point{x, 0}, point{x, (height - 1) * 0.4}, 10, 12*time.Millisecond, 0)
		}
	}
}

func (m *inputMapper) pinchGesture(event rfb.ViewerGesture) {
	width, height, scale := m.geometry()
	finished := event.Phase&(rfb.PhaseEnded|rfb.PhaseCancelled) != 0

	m.mu.Lock()
	if m.scroll != nil {
		m.mu.Unlock()
		return
	}
	if m.pinch == nil {
		if finished || event.Phase&(rfb.PhaseBegan|rfb.PhaseChanged) == 0 {
			m.mu.Unlock()
			return
		}
		if m.finger != nil {
			center := point{float64(event.X), float64(event.Y)}
			dx, dy := center.x-m.finger.at.x, center.y-m.finger.at.y
			radius := math.Hypot(dx, dy)
			if radius < scale {
				m.mu.Unlock()
				return
			}
			m.finger = nil
			m.pinch = &pinchState{
				center: center, radius: radius, scale: 1,
				angle: math.Atan2(-dy, dx) * 180 / math.Pi,
				kinds: make(map[rfb.GestureKind]bool),
			}
		} else {
			radius := min(100*scale, (width-1)/3, (height-1)/3)
			center := point{
				clamp(float64(event.X), radius, width-1-radius),
				clamp(float64(event.Y), radius, height-1-radius),
			}
			m.pinch = &pinchState{center: center, radius: radius, scale: 1, kinds: make(map[rfb.GestureKind]bool)}
		}
	}
	pinch := m.pinch
	if finished {
		delete(pinch.kinds, event.Kind)
		if len(pinch.kinds) > 0 {
			m.mu.Unlock()
			return
		}
		m.pinch = nil
		m.mu.Unlock()
		m.emit(nil, nil)
		return
	}
	pinch.kinds[event.Kind] = true
	if event.Kind == rfb.GestureKindMagnify {
		pinch.scale = clamp(pinch.scale*(1+event.Amount), 0.2, 5)
	} else {
		pinch.angle += event.Amount
	}
	fingers := pinch.fingers(width, height)
	m.mu.Unlock()
	m.emit(fingers, nil)
}

func (p *pinchState) fingers(width, height float64) []point {
	radians := p.angle * math.Pi / 180
	dx := p.radius * p.scale * math.Cos(radians)
	dy := -p.radius * p.scale * math.Sin(radians)
	return []point{
		{clamp(p.center.x-dx, 0, width-1), clamp(p.center.y-dy, 0, height-1)},
		{clamp(p.center.x+dx, 0, width-1), clamp(p.center.y+dy, 0, height-1)},
	}
}
