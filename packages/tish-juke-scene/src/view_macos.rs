//! AppKit (macOS) host for the jukebox drum scene.
//! Mirrors the UIKit `view.rs` API exactly — the MSL shaders and Metal renderer are unchanged.
//! Input mapping: mouse drag → orbit, vertical drag → lighting, scroll → zoom, pinch magnify → zoom.

use std::cell::RefCell;
use std::f32::consts::PI;
use std::sync::{Arc, Mutex};

use metal::{foreign_types::ForeignTypeRef, MetalLayerRef};
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{define_class, msg_send, sel, DefinedClass, MainThreadMarker, MainThreadOnly};
use objc2_app_kit::{NSEvent, NSMagnificationGestureRecognizer,
                     NSGestureRecognizerState, NSView};
use objc2_core_foundation::{CGPoint, CGRect, CGSize};
use objc2_foundation::{
    NSDefaultRunLoopMode, NSObject, NSObjectProtocol, NSRunLoop, NSRunLoopCommonModes,
};
use objc2_metal::MTLCreateSystemDefaultDevice;
use objc2_metal::MTLPixelFormat;
use objc2_quartz_core::{CACurrentMediaTime, CADisplayLink, CAMetalLayer};

// Note: tish-apple-common's scene_host factory is UIKit-only. On macOS the scene view is
// created directly via create_standalone_window() or from a tish:macos component.
use tishlang_core::{ObjectMap, Value};

use crate::audio::{play_selection_sound, set_audio_enabled};
use crate::camera::{advance_zoom, CameraParams};
use crate::hit_test::{pick_card_at_point, snap_angle_for_picked, PickCamera};
use crate::lights::{LightColors, LightIntensities};
use crate::renderer::{DrumRenderer, DragAxis, SceneState};
use crate::scene_data::{
    grid_slot_theta, parse_scene, queue_words_for_slots, scene_fingerprint, PreparedScene,
};
use crate::scene_events::{flush_scene_events, schedule_scene_event, SceneEvent};
use tishlang_ui::runtime::{RootId, LEGACY_ROOT_ID};

const TAP_DRAG_THRESHOLD: f32 = 8.0;
const TAP_MOVE_MAX: f32 = 8.0;
const TAP_DURATION_MAX: f64 = 0.25;
const ZOOM_AUTO_THRESHOLD: f32 = 0.5;
const LONG_PRESS_SECONDS: f64 = 0.35;

thread_local! {
    static CACHED_SCENE_VIEW: RefCell<Option<Retained<JukeSceneHostView>>> = RefCell::new(None);
}

fn shortest_angle_diff(from: f32, to: f32) -> f32 {
    let mut diff = to - from;
    while diff > PI { diff -= 2.0 * PI; }
    while diff < -PI { diff += 2.0 * PI; }
    diff
}

// ─── Shared helpers (identical to view.rs) ───────────────────────────────────

fn bool_prop(props: Option<&ObjectMap>, key: &str, default: bool) -> bool {
    props.and_then(|p| p.get(key))
        .map(|v| match v {
            tishlang_core::Value::Bool(b) => *b,
            tishlang_core::Value::Number(n) => *n != 0.0,
            _ => default,
        }).unwrap_or(default)
}

fn f32_prop(props: Option<&ObjectMap>, key: &str, default: f32) -> f32 {
    props.and_then(|p| p.get(key))
        .and_then(|v| v.as_number())
        .map(|n| n as f32)
        .unwrap_or(default)
}

fn fn_prop(props: Option<&ObjectMap>, key: &str) -> Option<Value> {
    props.and_then(|p| p.get(key)).and_then(|v| match v {
        Value::Function(_) => Some(v.clone()), _ => None,
    })
}

fn root_id_prop(props: Option<&ObjectMap>) -> RootId {
    props.and_then(|p| p.get("rootId"))
        .and_then(|v| v.as_number())
        .map(|n| n as RootId)
        .filter(|id| *id != 0)
        .unwrap_or(LEGACY_ROOT_ID)
}

fn toggle_queue_bit(mask: &mut Vec<u32>, slot: usize) {
    let word = slot / 32; let bit = slot % 32;
    while mask.len() <= word { mask.push(0); }
    mask[word] ^= 1u32 << bit;
}

fn queue_count(mask: &[u32]) -> u32 { mask.iter().map(|w| w.count_ones()).sum() }

fn clear_queue_bit(mask: &mut Vec<u32>, slot: usize) {
    let word = slot / 32; let bit = slot % 32;
    if word < mask.len() { mask[word] &= !(1u32 << bit); }
}

fn pick_camera(state: &Arc<Mutex<SceneState>>) -> PickCamera {
    let s = state.lock().unwrap();
    PickCamera { drum_angle: s.angle, camera_az: s.camera_az, zoom: s.zoom_display,
                 zoom_tight: s.zoom_tight, zoom_flat: s.zoom_flat }
}

fn begin_touch(state: &Arc<Mutex<SceneState>>) {
    let mut s = state.lock().unwrap();
    s.touch_active = true;
    s.press_started_at = Some(CACurrentMediaTime());
    s.angle_target = None;
    s.zoom_pending_after_snap = false;
    s.drag_velocity = 0.0;
    s.drag_axis = DragAxis::None;
}

fn end_touch(state: &Arc<Mutex<SceneState>>) {
    let mut s = state.lock().unwrap();
    s.touch_active = false;
    s.press_started_at = None;
}

// ─── ivars / inner types (same structure as iOS) ─────────────────────────────

pub struct PanIvars {
    pub state: Arc<Mutex<SceneState>>,
    pub prepared: RefCell<Option<PreparedScene>>,
    pub long_press_fired: RefCell<bool>,
    pub drag_occurred: RefCell<bool>,
    pub touch_start: RefCell<(f32, f32)>,
    pub drag_axis: RefCell<DragAxis>,
    pub last_tap_at: RefCell<f64>,
    pub pinch_base_zoom: RefCell<Option<f32>>,
    pub on_select: RefCell<Option<Value>>,
    pub on_queue: RefCell<Option<Value>>,
    pub on_open_settings: RefCell<Option<Value>>,
    pub root_id: RefCell<RootId>,
    pub view: RefCell<Option<Retained<JukeSceneHostView>>>,
}

struct SceneHost {
    state: Arc<Mutex<SceneState>>,
    prepared: Option<PreparedScene>,
    scene_fingerprint: u64,
    renderer: RefCell<Option<DrumRenderer>>,
    renderer_failed: RefCell<bool>,
    metal_layer: Retained<CAMetalLayer>,
}

pub struct HostIvars {
    pub metal_layer: Retained<CAMetalLayer>,
    host: RefCell<Option<SceneHost>>,
    display_link: RefCell<Option<Retained<CADisplayLink>>>,
    pan_target: Retained<JukeScenePanTarget>,
}

// ─── PanTarget (platform-agnostic gesture logic) ─────────────────────────────

define_class!(
    #[unsafe(super(NSObject))]
    #[thread_kind = MainThreadOnly]
    #[ivars = PanIvars]
    #[name = "JukeScenePanTargetMac"]
    pub struct JukeScenePanTarget;
    unsafe impl NSObjectProtocol for JukeScenePanTarget {}

    impl JukeScenePanTarget {
        // NSMagnificationGestureRecognizer calls this selector.
        #[unsafe(method(handleMagnify:))]
        fn handle_magnify(&self, recognizer: &NSMagnificationGestureRecognizer) {
            let state = unsafe { recognizer.state() };
            let mag = unsafe { recognizer.magnification() } as f32;
            let mut s = self.ivars().state.lock().unwrap();
            match state {
                NSGestureRecognizerState::Began => {
                    *self.ivars().pinch_base_zoom.borrow_mut() = Some(s.zoom);
                    s.pinch_active = true;
                }
                NSGestureRecognizerState::Changed => {
                    let base = self.ivars().pinch_base_zoom.borrow().unwrap_or(s.zoom);
                    s.zoom = (base + mag).clamp(0.0, 1.0);
                }
                _ => {
                    s.pinch_active = false;
                    *self.ivars().pinch_base_zoom.borrow_mut() = None;
                }
            }
        }
    }
);

impl JukeScenePanTarget {
    fn on_touch_began(&self, x: f32, y: f32) {
        *self.ivars().long_press_fired.borrow_mut() = false;
        *self.ivars().drag_occurred.borrow_mut() = false;
        *self.ivars().touch_start.borrow_mut() = (x, y);
        begin_touch(&self.ivars().state);
    }

    fn on_touch_moved(&self, x: f32, y: f32) {
        if *self.ivars().drag_occurred.borrow() {
            self.apply_drag_delta(x, y);
            return;
        }
        let (sx, sy) = *self.ivars().touch_start.borrow();
        if ((x - sx) * (x - sx) + (y - sy) * (y - sy)).sqrt() <= TAP_DRAG_THRESHOLD {
            return;
        }
        { self.ivars().state.lock().unwrap().press_started_at = None; }
        *self.ivars().drag_occurred.borrow_mut() = true;
        self.apply_drag_delta(x, y);
    }

    fn apply_drag_delta(&self, x: f32, y: f32) {
        let (sx, sy) = *self.ivars().touch_start.borrow();
        let dx = x - sx; let dy = y - sy;
        let view_pair = self.ivars().view.borrow().clone();
        let (view_w, view_h) = view_pair.as_ref().map(|v| {
            let scale = backing_scale(v);
            let bounds = unsafe { v.bounds() };
            ((bounds.size.width as f32 * scale).max(1.0), (bounds.size.height as f32 * scale).max(1.0))
        }).unwrap_or((760.0, 760.0));
        let mut s = self.ivars().state.lock().unwrap();
        s.angle_target = None;
        let params = CameraParams {
            zoom: s.zoom_display, zoom_tight: s.zoom_tight, zoom_flat: s.zoom_flat,
            aspect: view_w / view_h, height_total: s.height_total,
            radius: s.radius, camera_az: s.camera_az,
        };
        let delta_az = params.drag_azimuth_delta(dx, view_h);
        s.camera_az += delta_az;
        s.drag_velocity = delta_az * 60.0;
        s.lighting = (s.lighting - dy * 0.003).clamp(0.0, 1.0);
        *self.ivars().touch_start.borrow_mut() = (x, y);
    }

    fn on_touch_ended_at(&self, x: f32, y: f32) {
        let long_fired = *self.ivars().long_press_fired.borrow();
        let drag = *self.ivars().drag_occurred.borrow();
        if !long_fired && !drag {
            if let Some(view) = self.ivars().view.borrow().clone() {
                let (sx, sy) = *self.ivars().touch_start.borrow();
                let scale = backing_scale(&view);
                let bounds = unsafe { view.bounds() };
                let vw = (bounds.size.width as f32 * scale).max(1.0);
                let vh = (bounds.size.height as f32 * scale).max(1.0);
                let move_dist = ((x - sx) * (x - sx) + (y - sy) * (y - sy)).sqrt();
                let tap_dur = self.ivars().state.lock().unwrap().press_started_at
                    .map(|t| CACurrentMediaTime() - t).unwrap_or(TAP_DURATION_MAX + 1.0);
                let quick_tap = tap_dur <= TAP_DURATION_MAX && move_dist <= TAP_MOVE_MAX;
                self.try_select_at(sx * scale, sy * scale, vw, vh);
                if quick_tap {
                    let now = CACurrentMediaTime();
                    let last = *self.ivars().last_tap_at.borrow();
                    if now - last >= 0.35 {
                        *self.ivars().last_tap_at.borrow_mut() = now;
                    }
                }
            }
        }
        end_touch(&self.ivars().state);
    }

    fn check_long_press(&self) {
        if *self.ivars().long_press_fired.borrow() || *self.ivars().drag_occurred.borrow() {
            return;
        }
        let started = { self.ivars().state.lock().unwrap().press_started_at };
        let Some(t) = started else { return; };
        if CACurrentMediaTime() - t < LONG_PRESS_SECONDS { return; }
        *self.ivars().long_press_fired.borrow_mut() = true;
        self.ivars().state.lock().unwrap().press_started_at = None;
        if let Some(view) = self.ivars().view.borrow().clone() {
            let (sx, sy) = *self.ivars().touch_start.borrow();
            let scale = backing_scale(&view);
            let bounds = unsafe { view.bounds() };
            let vw = (bounds.size.width as f32 * scale).max(1.0);
            let vh = (bounds.size.height as f32 * scale).max(1.0);
            self.try_queue_at(sx * scale, sy * scale, vw, vh);
        }
    }

    fn try_select_at(&self, px: f32, py: f32, vw: f32, vh: f32) -> bool {
        let cam = pick_camera(&self.ivars().state);
        let prepared_opt = self.ivars().prepared.borrow().clone();
        let Some(prepared) = prepared_opt else { return false; };
        let Some(picked) = pick_card_at_point(&prepared, cam, px, py, vw, vh) else { return false; };
        let snap = snap_angle_for_picked(
            self.ivars().state.lock().unwrap().angle,
            self.ivars().state.lock().unwrap().camera_az,
            &prepared, &picked,
        );
        {
            let mut s = self.ivars().state.lock().unwrap();
            s.active_slot = Some(picked.slot_index);
            s.active_uri = picked.uri.clone();
            s.active_title = picked.title.clone();
            s.active_accent = picked.accent;
            s.active_bg = picked.bg;
            s.active_alt = picked.alt;
            s.angle_target = Some(snap);
            if s.zoom < ZOOM_AUTO_THRESHOLD {
                s.zoom_pending_after_snap = true;
            }
            clear_queue_bit(&mut s.queued_mask, picked.slot_index);
        }
        play_selection_sound();
        let root_id = *self.ivars().root_id.borrow();
        schedule_scene_event(SceneEvent::Select(picked.slot_index));
        true
    }

    fn try_queue_at(&self, px: f32, py: f32, vw: f32, vh: f32) {
        let cam = pick_camera(&self.ivars().state);
        let prepared_opt = self.ivars().prepared.borrow().clone();
        let Some(prepared) = prepared_opt else { return; };
        let Some(picked) = pick_card_at_point(&prepared, cam, px, py, vw, vh) else { return; };
        toggle_queue_bit(&mut self.ivars().state.lock().unwrap().queued_mask, picked.slot_index);
        schedule_scene_event(SceneEvent::Queue(picked.slot_index));
    }
}

// ─── NSView host ─────────────────────────────────────────────────────────────

fn backing_scale(view: &JukeSceneHostView) -> f32 {
    unsafe { view.window() }
        .map(|w| unsafe { w.backingScaleFactor() } as f32)
        .unwrap_or(2.0)
}

fn mouse_point(event: &NSEvent, view: &JukeSceneHostView) -> (f32, f32) {
    // NSView coordinates: origin bottom-left, y up. Metal: origin top-left, y down.
    let loc = unsafe { event.locationInWindow() };
    let local = unsafe { view.convertPoint_fromView(loc, None) };
    let scale = backing_scale(view);
    let bounds = unsafe { view.bounds() };
    let x = local.x as f32 * scale;
    let y = (bounds.size.height - local.y) as f32 * scale; // flip Y
    (x, y)
}

define_class!(
    #[unsafe(super(NSView))]
    #[thread_kind = MainThreadOnly]
    #[ivars = HostIvars]
    #[name = "JukeSceneHostViewMac"]
    pub struct JukeSceneHostView;
    unsafe impl NSObjectProtocol for JukeSceneHostView {}

    impl JukeSceneHostView {
        // CADisplayLink fires this every frame.
        #[unsafe(method(displayLinkTick:))]
        fn display_link_tick(&self, _link: Option<&AnyObject>) {
            let pan = &self.ivars().pan_target;
            let root_id = *pan.ivars().root_id.borrow();
            let on_select = pan.ivars().on_select.borrow().clone();
            let on_queue = pan.ivars().on_queue.borrow().clone();
            let on_open_settings = pan.ivars().on_open_settings.borrow().clone();
            flush_scene_events(root_id, &on_select, &on_queue, &on_open_settings);
            let Some(mut host) = self.ivars().host.borrow_mut().take() else { return; };
            host.draw_frame();
            *self.ivars().host.borrow_mut() = Some(host);
            self.ivars().pan_target.check_long_press();
        }

        // Resize: update CAMetalLayer drawable size.
        #[unsafe(method(layout))]
        fn layout(&self) {
            unsafe { let _: () = msg_send![super(self), layout]; }
            layout_metal_layer(self);
        }

        // Start display link when window is attached.
        #[unsafe(method(viewDidMoveToWindow))]
        fn view_did_move_to_window(&self) {
            let mtm = MainThreadMarker::new().unwrap();
            if unsafe { self.window() }.is_some() {
                start_display_link(mtm, self);
            } else {
                stop_display_link(self);
            }
        }

        // Mouse events → same orbit/lighting logic as iOS touch.
        #[unsafe(method(mouseDown:))]
        fn mouse_down(&self, event: &NSEvent) {
            let (x, y) = mouse_point(event, self);
            self.ivars().pan_target.on_touch_began(x, y);
        }
        #[unsafe(method(mouseDragged:))]
        fn mouse_dragged(&self, event: &NSEvent) {
            let (x, y) = mouse_point(event, self);
            self.ivars().pan_target.on_touch_moved(x, y);
        }
        #[unsafe(method(mouseUp:))]
        fn mouse_up(&self, event: &NSEvent) {
            let (x, y) = mouse_point(event, self);
            self.ivars().pan_target.on_touch_ended_at(x, y);
        }

        // Scroll wheel → zoom.
        #[unsafe(method(scrollWheel:))]
        fn scroll_wheel(&self, event: &NSEvent) {
            let dy = unsafe { event.scrollingDeltaY() } as f32;
            let mut s = self.ivars().pan_target.ivars().state.lock().unwrap();
            s.zoom = (s.zoom - dy * 0.004).clamp(0.0, 1.0);
        }

        // Accept key and mouse events.
        #[unsafe(method(acceptsFirstResponder))]
        fn accepts_first_responder(&self) -> bool { true }
    }
);

impl JukeSceneHostView {
    fn metal_layer_ref(&self) -> &MetalLayerRef {
        let ptr = Retained::as_ptr(&self.ivars().host.borrow().as_ref().unwrap().metal_layer)
            as *mut objc2::runtime::AnyObject;
        unsafe { MetalLayerRef::from_ptr(ptr as *mut _) }
    }
}

fn layout_metal_layer(view: &JukeSceneHostView) {
    let bounds = unsafe { view.bounds() };
    let scale = backing_scale(view);
    // Borrow the retained layer handle before calling setFrame to avoid temporary drop.
    let layer: Retained<CAMetalLayer> = view.ivars().host.borrow().as_ref().unwrap().metal_layer.clone();
    layer.setFrame(CGRect::new(CGPoint::new(0.0, 0.0), CGSize { width: bounds.size.width, height: bounds.size.height }));
    layer.setContentsScale(scale as f64);
    layer.setDrawableSize(CGSize {
        width: bounds.size.width * scale as f64,
        height: bounds.size.height * scale as f64,
    });
}

fn start_display_link(mtm: MainThreadMarker, view: &JukeSceneHostView) {
    if view.ivars().display_link.borrow().is_some() { return; }
    let link = unsafe { CADisplayLink::displayLinkWithTarget_selector(view, sel!(displayLinkTick:)) };
    unsafe {
        link.addToRunLoop_forMode(&NSRunLoop::mainRunLoop(), &NSDefaultRunLoopMode);
        link.addToRunLoop_forMode(&NSRunLoop::mainRunLoop(), &NSRunLoopCommonModes);
    }
    *view.ivars().display_link.borrow_mut() = Some(link);
}

fn stop_display_link(view: &JukeSceneHostView) {
    if let Some(link) = view.ivars().display_link.borrow_mut().take() {
        unsafe { link.invalidate(); }
    }
}

// ─── SceneHost (identical to iOS) ────────────────────────────────────────────

impl SceneHost {
    fn sync_drawable_size(&self) {
        // No-op: layout_metal_layer handles this on the view resize path.
    }

    fn metal_layer_ref(&self) -> &MetalLayerRef {
        let ptr = Retained::as_ptr(&self.metal_layer) as *mut objc2::runtime::AnyObject;
        unsafe { MetalLayerRef::from_ptr(ptr as *mut _) }
    }

    fn reset_renderer(&self) {
        *self.renderer.borrow_mut() = None;
        *self.renderer_failed.borrow_mut() = false;
    }

    fn draw_frame(&mut self) {
        {
            let mut s = self.state.lock().unwrap();
            const DT: f32 = 1.0 / 60.0;
            if let Some(target) = s.angle_target {
                let diff = shortest_angle_diff(s.angle, target);
                if diff.abs() < 0.003 {
                    s.angle = target; s.angle_target = None;
                    if s.zoom_pending_after_snap { s.zoom = 1.0; s.zoom_pending_after_snap = false; }
                } else {
                    s.angle += diff * 0.12;
                }
                s.drag_velocity = 0.0;
            } else if !s.touch_active {
                s.camera_az += s.drag_velocity / 60.0;
                if s.spin != 0.0 && s.cols > 0 {
                    s.camera_az += s.spin * (2.0 * PI / s.cols as f32) * DT;
                }
                s.drag_velocity *= 0.94;
            }
            advance_zoom(&mut s);
        }
        let layer = self.metal_layer_ref();
        let size = layer.drawable_size();
        if size.width < 1.0 || size.height < 1.0 { return; }
        let Some(drawable) = layer.next_drawable() else { return; };
        if self.renderer.borrow().is_none() && !*self.renderer_failed.borrow() {
            let created = DrumRenderer::new(self.state.clone(), self.prepared.as_ref());
            if created.is_none() { *self.renderer_failed.borrow_mut() = true; }
            *self.renderer.borrow_mut() = created;
        }
        let mut slot = self.renderer.borrow_mut();
        let Some(renderer) = slot.as_mut() else { return; };
        renderer.draw(drawable, size.width as f32, size.height as f32);
    }
}

fn make_initial_state(prepared: Option<&PreparedScene>, spin: f32, props: Option<&ObjectMap>) -> SceneState {
    let cols = prepared.map(|p| p.layout.cols).unwrap_or(1);
    let total_slots = prepared.map(|p| p.layout.total_slots.max(p.cards.len() as u32)).unwrap_or(1);
    let words = queue_words_for_slots(total_slots);
    let init_angle = prepared.and_then(|p| p.cards.iter().find(|c| !c.empty)
        .map(|c| -grid_slot_theta(c.c, c.r, p.layout.cols, p.layout.rows))).unwrap_or(0.0);
    SceneState {
        angle: init_angle, camera_az: 0.0, drag_velocity: 0.0, spin, cols,
        zoom: 0.0, zoom_display: 0.0, zoom_velocity: 0.0, pinch_active: false,
        lighting: f32_prop(props, "lighting", 0.5),
        zoom_tight: f32_prop(props, "zoomTight", 0.95),
        zoom_flat: f32_prop(props, "zoomFlat", 0.0),
        show_categories: bool_prop(props, "showCategories", true),
        audio_enabled: bool_prop(props, "audioEnabled", true),
        active_slot: None, active_uri: String::new(), active_title: String::new(),
        angle_target: None, zoom_pending_after_snap: false,
        queued_mask: vec![0u32; words], total_slots,
        touch_active: false, press_started_at: None, drag_axis: DragAxis::None,
        time: 0.0, active_accent: [0.0; 3], active_bg: [0.1, 0.1, 0.15],
        active_alt: [1.0, 0.4, 0.8],
        height_total: prepared.map(|p| p.layout.height_total).unwrap_or(2.0),
        radius: prepared.map(|p| p.layout.radius).unwrap_or(8.0),
        light_intensities: LightIntensities::default(),
        light_colors: LightColors::default(),
        led_card_slot: None, local_led1_int: 0.0, local_led2_int: 0.0,
    }
}

// ─── Factory + public API ─────────────────────────────────────────────────────

/// Create a Metal-backed NSView with the jukebox scene, and cache it globally.
/// Called by `create_standalone_window` from the Swift AppDelegate (or from a tish:macos component).
pub fn create_scene_host_view(
    mtm: MainThreadMarker,
    width: f64,
    height: f64,
    props: Option<&ObjectMap>,
) -> Option<Retained<objc2_app_kit::NSView>> {
    if let Some(cached) = CACHED_SCENE_VIEW.with(|s| s.borrow().clone()) {
        apply_scene_props(&cached, props, width, height);
        return Some(unsafe { Retained::cast(cached) });
    }
    let prepared = props.and_then(|p| p.get("scene")).and_then(|s| parse_scene(s));
    let spin = f32_prop(props, "spin", 0.0);
    let prepared_fp = prepared.as_ref().map(scene_fingerprint).unwrap_or(0);
    let state = Arc::new(Mutex::new(make_initial_state(prepared.as_ref(), spin, props)));
    set_audio_enabled(state.lock().unwrap().audio_enabled);

    let metal_layer = CAMetalLayer::new();
    if let Some(device) = MTLCreateSystemDefaultDevice() {
        metal_layer.setDevice(Some(&device));
    }
    metal_layer.setPixelFormat(MTLPixelFormat::BGRA8Unorm);
    metal_layer.setFramebufferOnly(true);

    let pan_target: Retained<JukeScenePanTarget> = unsafe {
        let alloc = JukeScenePanTarget::alloc(mtm);
        let partial = alloc.set_ivars(PanIvars {
            state: state.clone(),
            prepared: RefCell::new(prepared.clone()),
            long_press_fired: RefCell::new(false),
            drag_occurred: RefCell::new(false),
            touch_start: RefCell::new((0.0, 0.0)),
            drag_axis: RefCell::new(DragAxis::None),
            last_tap_at: RefCell::new(0.0),
            pinch_base_zoom: RefCell::new(None),
            on_select: RefCell::new(fn_prop(props, "onSelect")),
            on_queue: RefCell::new(fn_prop(props, "onQueue")),
            on_open_settings: RefCell::new(fn_prop(props, "onOpenSettings")),
            root_id: RefCell::new(root_id_prop(props)),
            view: RefCell::new(None),
        });
        msg_send![super(partial), init]
    };

    let view: Retained<JukeSceneHostView> = unsafe {
        let alloc = JukeSceneHostView::alloc(mtm);
        let partial = alloc.set_ivars(HostIvars {
            metal_layer: metal_layer.clone(),
            host: RefCell::new(None),
            display_link: RefCell::new(None),
            pan_target: pan_target.clone(),
        });
        msg_send![super(partial), init]
    };
    *pan_target.ivars().view.borrow_mut() = Some(view.clone());

    // Configure NSView to host the Metal layer directly.
    // Note: we hold `metal_layer` in `SceneHost`, so it lives as long as the host.
    unsafe {
        view.setWantsLayer(true);
        // Metal layer is a CALayer subclass — cast via raw pointer.
        let ca_layer_ptr = Retained::as_ptr(&metal_layer) as *const objc2_quartz_core::CALayer;
        view.setLayer(Some(&*ca_layer_ptr));
    }

    // Pinch recognizer → handleMagnify: on the pan target.
    let recognizer = unsafe {
        NSMagnificationGestureRecognizer::initWithTarget_action(
            NSMagnificationGestureRecognizer::alloc(mtm),
            Some(&*pan_target),
            Some(sel!(handleMagnify:)),
        )
    };
    unsafe { view.addGestureRecognizer(&recognizer); }

    let host = SceneHost {
        state: state.clone(), prepared, scene_fingerprint: prepared_fp,
        renderer: RefCell::new(None), renderer_failed: RefCell::new(false),
        metal_layer: metal_layer.clone(),
    };
    *view.ivars().host.borrow_mut() = Some(host);

    unsafe {
        view.setFrame(CGRect::new(CGPoint::new(0.0, 0.0),
            CGSize { width: width.max(1.0), height: height.max(1.0) }));
    }

    CACHED_SCENE_VIEW.with(|s| { *s.borrow_mut() = Some(view.clone()); });
    Some(unsafe { Retained::cast(view) })
}

fn apply_scene_props(view: &JukeSceneHostView, props: Option<&ObjectMap>, width: f64, height: f64) {
    let prepared = props.and_then(|p| p.get("scene")).and_then(|s| parse_scene(s));
    let spin = f32_prop(props, "spin", 0.0);
    unsafe {
        view.setFrame(CGRect::new(CGPoint::new(0.0, 0.0),
            CGSize { width: width.max(1.0), height: height.max(1.0) }));
    }
    *view.ivars().pan_target.ivars().prepared.borrow_mut() = prepared.clone();
    *view.ivars().pan_target.ivars().on_select.borrow_mut() = fn_prop(props, "onSelect");
    *view.ivars().pan_target.ivars().on_queue.borrow_mut() = fn_prop(props, "onQueue");
    *view.ivars().pan_target.ivars().on_open_settings.borrow_mut() = fn_prop(props, "onOpenSettings");
    *view.ivars().pan_target.ivars().root_id.borrow_mut() = root_id_prop(props);
    if let Some(host) = view.ivars().host.borrow_mut().as_mut() {
        let new_fp = prepared.as_ref().map(scene_fingerprint).unwrap_or(0);
        if new_fp != host.scene_fingerprint {
            host.reset_renderer();
            let mut s = make_initial_state(prepared.as_ref(), spin, props);
            s.lighting = host.state.lock().unwrap().lighting;
            *host.state.lock().unwrap() = s;
        }
        host.prepared = prepared;
        host.scene_fingerprint = new_fp;
        let mut s = host.state.lock().unwrap();
        s.spin = spin;
        if let Some(props) = props {
            s.lighting = f32_prop(Some(props), "lighting", s.lighting);
            s.zoom_tight = f32_prop(Some(props), "zoomTight", s.zoom_tight);
            s.zoom_flat = f32_prop(Some(props), "zoomFlat", s.zoom_flat);
            s.show_categories = bool_prop(Some(props), "showCategories", s.show_categories);
            s.audio_enabled = bool_prop(Some(props), "audioEnabled", s.audio_enabled);
        }
        set_audio_enabled(s.audio_enabled);
    }
}

/// Called by lib.rs ensure_factory(). On macOS the scene view is not registered with the
/// UIKit factory — it is created directly from create_scene_host_view or a tish:macos component.
pub fn install_scene_factory() {}

fn with_scene_state<T>(f: impl FnOnce(&SceneState) -> T) -> Option<T> {
    CACHED_SCENE_VIEW.with(|slot| {
        slot.borrow().as_ref().and_then(|view| {
            view.ivars().host.borrow().as_ref()
                .and_then(|host| host.state.lock().ok().map(|s| f(&s)))
        })
    })
}

pub fn active_slot_index() -> i64 {
    with_scene_state(|s| s.active_slot.map(|i| i as i64).unwrap_or(-1)).unwrap_or(-1)
}
pub fn active_uri_value() -> String { with_scene_state(|s| s.active_uri.clone()).unwrap_or_default() }
pub fn active_title_value() -> String { with_scene_state(|s| s.active_title.clone()).unwrap_or_default() }
pub fn queued_slot_count() -> i64 { with_scene_state(|s| queue_count(&s.queued_mask) as i64).unwrap_or(0) }
pub fn lighting_value() -> f32 { with_scene_state(|s| s.lighting).unwrap_or(0.5) }

pub fn set_lighting_value(v: f32) {
    if let Some(view) = CACHED_SCENE_VIEW.with(|s| s.borrow().clone()) {
        if let Some(host) = view.ivars().host.borrow().as_ref() {
            if let Ok(mut s) = host.state.lock() { s.lighting = v.clamp(0.0, 1.0); }
        }
    }
}

pub fn reset_scene_camera() {
    if let Some(view) = CACHED_SCENE_VIEW.with(|s| s.borrow().clone()) {
        if let Some(host) = view.ivars().host.borrow().as_ref() {
            if let Ok(mut s) = host.state.lock() {
                s.zoom = 0.0; s.zoom_display = 0.0; s.zoom_velocity = 0.0;
                s.pinch_active = false; s.zoom_pending_after_snap = false;
                s.active_slot = None; s.active_uri.clear(); s.active_title.clear();
                s.angle_target = None; s.camera_az = 0.0; s.drag_velocity = 0.0;
            }
        }
    }
}
