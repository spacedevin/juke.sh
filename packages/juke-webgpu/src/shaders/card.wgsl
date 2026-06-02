// card.wgsl — textured cards with atlas sampling + queue/active glow. WGSL twin of the
// MSL tex_vertex / tex_fragment. scene_common.wgsl is prepended at build time.
//
// TexVertex layout (stride 48): pos(f32x3) uv(f32x2) slot_index(f32) local_uv(f32x2) is_empty(f32) normal(f32x3)
// Group 0 binding 0 = SceneUniforms (from scene_common, shared with solid pipeline).
// Group 0 binding 1 = sampler, 2 = atlas texture, 3 = CardUniforms.
//
// ⚠ CardUniforms divergence from MSL:
//   MSL: `uint queued[16]`  — 4-byte stride, 64 bytes total.
//   WGSL: `array<u32,16>` in a uniform has 16-byte stride → 256 bytes. Use vec4<u32> packing.
//   We pack as `array<vec4<u32>,4>` (64 bytes) and index: q[w/4][w%4].

struct CardUniforms {
  queued: array<vec4<u32>, 4>,
  slot_count: u32,
  _pad0: u32,
  _pad1: u32,
  _pad2: u32,
};
@group(0) @binding(1) var atlas_sm: sampler;
@group(0) @binding(2) var atlas: texture_2d<f32>;
@group(0) @binding(3) var<uniform> cu: CardUniforms;

struct CardIn {
  @location(0) position: vec3<f32>,
  @location(1) uv: vec2<f32>,
  @location(2) slot_index: f32,
  @location(3) local_uv: vec2<f32>,
  @location(4) is_empty: f32,
  @location(5) normal: vec3<f32>,
};
struct CardOut {
  @builtin(position) position: vec4<f32>,
  @location(0) uv: vec2<f32>,
  @location(1) slot_index: f32,
  @location(2) local_uv: vec2<f32>,
  @location(3) is_empty: f32,
  @location(4) world_pos: vec3<f32>,
  @location(5) world_normal: vec3<f32>,
};

fn slot_is_queued(idx: i32) -> bool {
  if (idx < 0 || idx >= i32(cu.slot_count)) { return false; }
  let w = u32(idx) / 32u;
  let bit = u32(idx) % 32u;
  if (w >= 16u) { return false; }
  return ((cu.queued[w / 4u][w % 4u] >> bit) & 1u) != 0u;
}

@vertex
fn vs_main(in: CardIn) -> CardOut {
  var out: CardOut;
  let wp = rotate_y(in.position, u.angle);
  let wn = rotate_y(in.normal, u.angle);
  out.position = project(wp);
  out.uv = in.uv;
  out.slot_index = in.slot_index;
  out.local_uv = in.local_uv;
  out.is_empty = in.is_empty;
  out.world_pos = wp;
  out.world_normal = wn;
  return out;
}

@fragment
fn fs_main(in: CardOut) -> @location(0) vec4<f32> {
  // textureSample requires uniform control flow — always sample, then select result.
  let sampled = textureSample(atlas, atlas_sm, in.uv);
  var c: vec4<f32>;
  if (in.is_empty > 0.5) {
    let edge = min(min(in.local_uv.x, 1.0 - in.local_uv.x),
                   min(in.local_uv.y, 1.0 - in.local_uv.y));
    let border = smoothstep(0.08, 0.02, edge);
    c = vec4<f32>(0.06, 0.05, 0.08, 0.55 + border * 0.25);
  } else {
    c = sampled;
    if (c.a < 0.05) { discard; }
  }
  let idx = i32(in.slot_index + 0.5);
  let is_active = u.active_slot >= 0.0 && abs(in.slot_index - u.active_slot) < 0.5;
  let is_queued = slot_is_queued(idx);
  var glow = 0.0;
  if (is_queued) {
    glow = smoothstep(0.72, 1.0, in.local_uv.y) * 0.85;
  }
  if (is_active) {
    let edge = min(min(in.local_uv.x, 1.0 - in.local_uv.x),
                   min(in.local_uv.y, 1.0 - in.local_uv.y));
    glow = max(glow, smoothstep(0.05, 0.0, edge) * 0.55);
  }
  let cyan = vec3<f32>(0.0, 0.95, 1.0);
  c = vec4<f32>(mix(c.rgb, cyan, glow), c.a);
  let rgb = shade_surface(c.rgb, in.world_pos, in.world_normal, glow * 0.6);
  return vec4<f32>(tonemap_final(rgb), c.a);
}
