// tracker.wgsl — additive-blended LED tracker spheres orbiting the active card.
// WGSL twin of MSL tracker_vertex / tracker_fragment. scene_common.wgsl prepended.
// TrackerVertex: pos(f32x3) intensity(f32), stride 16.

struct TrackerIn {
  @location(0) position: vec3<f32>,
  @location(1) intensity: f32,
};
struct TrackerOut {
  @builtin(position) position: vec4<f32>,
  @location(0) intensity: f32,
  @location(1) world_pos: vec3<f32>,
};

@vertex
fn vs_main(in: TrackerIn) -> TrackerOut {
  var out: TrackerOut;
  out.world_pos = in.position;
  out.position = project(in.position);
  out.intensity = in.intensity;
  return out;
}

@fragment
fn fs_main(in: TrackerOut) -> @location(0) vec4<f32> {
  if (u.tracker_mask < 0.5) { discard; }
  let rgb = vec3<f32>(1.0, 0.93, 0.73) * in.intensity * 2.5;
  let alpha = clamp(in.intensity * 1.2, 0.0, 1.0);
  return vec4<f32>(tonemap_final(rgb), alpha);
}
