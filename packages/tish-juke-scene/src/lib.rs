//! Metal jukebox scene — drum preview + optional card instances for `<SceneView />`.
//! Supports iOS (UIKit) and macOS (AppKit). The MSL shaders are identical on both platforms.

use std::sync::Arc;

use tishlang_core::{ObjectMap, Value};

#[cfg(any(target_os = "ios", target_os = "macos"))]
mod audio;
#[cfg(any(target_os = "ios", target_os = "macos"))]
mod camera;
#[cfg(any(target_os = "ios", target_os = "macos"))]
mod lights;
#[cfg(any(target_os = "ios", target_os = "macos"))]
mod hit_test;
#[cfg(any(target_os = "ios", target_os = "macos"))]
mod renderer;
#[cfg(any(target_os = "ios", target_os = "macos"))]
mod scene_data;
#[cfg(any(target_os = "ios", target_os = "macos"))]
mod scene_events;

// Platform-specific view hosts. Both expose the same public API:
//   install_scene_factory, active_slot_index, active_uri_value, active_title_value,
//   queued_slot_count, lighting_value, set_lighting_value, reset_scene_camera.
#[cfg(target_os = "ios")]
mod view;
#[cfg(target_os = "ios")]
use view as platform_view;

#[cfg(target_os = "macos")]
mod view_macos;
#[cfg(target_os = "macos")]
use view_macos as platform_view;

#[cfg(any(target_os = "ios", target_os = "macos"))]
fn ensure_factory() {
    platform_view::install_scene_factory();
}

#[cfg(not(any(target_os = "ios", target_os = "macos")))]
fn ensure_factory() {}

/// Native module: `import { ..., version } from "tish:juke-scene"`.
pub fn juke_scene_object() -> Value {
    ensure_factory();

    let create = Value::native(|_args: &[Value]| Value::Null);

    let debug_parse = Value::native(|args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        {
            let scene = args.first().cloned().unwrap_or(Value::Null);
            return Value::String(scene_data::debug_scene_parse(&scene).into());
        }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        {
            let _ = args;
            Value::String("apple only".into())
        }
    });

    let get_active_index = Value::native(|_args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        { return Value::Number(platform_view::active_slot_index() as f64); }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        { Value::Number(-1.0) }
    });

    let get_active_uri = Value::native(|_args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        { return Value::String(platform_view::active_uri_value().into()); }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        { Value::String(String::new().into()) }
    });

    let get_active_title = Value::native(|_args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        { return Value::String(platform_view::active_title_value().into()); }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        { Value::String(String::new().into()) }
    });

    let get_queued_count = Value::native(|_args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        { return Value::Number(platform_view::queued_slot_count() as f64); }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        { Value::Number(0.0) }
    });

    let get_lighting = Value::native(|_args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        { return Value::Number(platform_view::lighting_value() as f64); }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        { Value::Number(0.5) }
    });

    let set_lighting = Value::native(|args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        {
            let v = args.first().and_then(|v| v.as_number()).unwrap_or(0.5) as f32;
            platform_view::set_lighting_value(v);
        }
        #[cfg(not(any(target_os = "ios", target_os = "macos")))]
        { let _ = args; }
        Value::Null
    });

    let reset_scene_camera = Value::native(|_args: &[Value]| {
        #[cfg(any(target_os = "ios", target_os = "macos"))]
        { platform_view::reset_scene_camera(); }
        Value::Null
    });

    let mut m = ObjectMap::default();
    m.insert(Arc::from("createSceneView"), create);
    m.insert(Arc::from("debugSceneParse"), debug_parse);
    m.insert(Arc::from("getActiveIndex"), get_active_index);
    m.insert(Arc::from("getActiveUri"), get_active_uri);
    m.insert(Arc::from("getActiveTitle"), get_active_title);
    m.insert(Arc::from("getQueuedCount"), get_queued_count);
    m.insert(Arc::from("getLighting"), get_lighting);
    m.insert(Arc::from("setLighting"), set_lighting);
    m.insert(Arc::from("resetSceneCamera"), reset_scene_camera);
    m.insert(
        Arc::from("version"),
        Value::String("0.5.0-scene-port".into()),
    );
    Value::object(m)
}
