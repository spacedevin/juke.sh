// scene_common.wgsl — shared WGSL contract, string-prepended to every drum shader
// (WGSL has no #include). This is the divergent twin of the MSL shared helpers in
// tish-juke-scene/src/renderer.rs (project / shade_surface / env_reflection / apply_fog).
// The SceneUniforms layout is byte-identical to the Rust `SceneUniforms` struct, and the
// engine (lights.tish) packs the same flat f32[96] array the Metal renderer packs.

struct SceneUniforms {
  // 25 scalars + 3 pad floats — pads 16-byte-align the first vec4 (offset 112), exactly
  // like the `_pad_cam: [f32; 3]` in the Rust struct.
  angle: f32, aspect: f32, proj_f: f32, active_slot: f32,
  lighting: f32, time: f32, neon_intensity: f32, show_categories: f32,
  zoom_display: f32, neon_emissive: f32, floor_y: f32, depth_near: f32,
  depth_far: f32, drum_radius: f32, active_theta: f32, tracker_mask: f32,
  camera_az: f32, hemi_i: f32, dir_i: f32, amb_i: f32,
  cam_i: f32, fill_white_i: f32, fill_amber_i: f32, fill_pink_i: f32,
  fill_front_i: f32, _pad0: f32, _pad1: f32, _pad2: f32,
  cam_pos: vec4<f32>, amb_color: vec4<f32>, cam_light_color: vec4<f32>,
  point_color1: vec4<f32>, point_color2: vec4<f32>, neon_color1: vec4<f32>, neon_color2: vec4<f32>,
  local_led1: vec4<f32>, local_led2: vec4<f32>, led_color: vec4<f32>,
  active_accent: vec4<f32>, active_bg: vec4<f32>, active_alt: vec4<f32>,
  tracker0: vec4<f32>, tracker1: vec4<f32>, tracker2: vec4<f32>, tracker3: vec4<f32>,
};

// Shared at group(0) binding(0) across all pipelines (explicit pipeline layout in main.tish).
@group(0) @binding(0) var<uniform> u: SceneUniforms;

fn rotate_y(p: vec3<f32>, a: f32) -> vec3<f32> {
  let c = cos(a);
  let s = sin(a);
  return vec3<f32>(c * p.x + s * p.z, p.y, -s * p.x + c * p.z);
}

// Manual view + perspective divide (no matrices), matching the MSL `project()`. Metal and
// WebGPU share NDC conventions (z in [0,1], y-up), so this ports verbatim — no Y flip.
fn project(p: vec3<f32>) -> vec4<f32> {
  let cam = u.cam_pos.xyz;
  let forward = normalize(-cam); // target = origin
  let right = normalize(cross(forward, vec3<f32>(0.0, 1.0, 0.0)));
  let up = cross(right, forward);
  let rel = p - cam;
  let eye_x = dot(rel, right);
  let eye_y = dot(rel, up);
  let eye_z = dot(rel, forward);
  if (eye_z <= u.depth_near) {
    return vec4<f32>(0.0, 0.0, 2.0, 1.0); // behind near plane → clipped
  }
  let ndc = vec2<f32>(eye_x * u.proj_f / u.aspect, eye_y * u.proj_f) / eye_z;
  let depth = (eye_z - u.depth_near) / (u.depth_far - u.depth_near);
  return vec4<f32>(ndc, min(depth, 0.9999), 1.0);
}

fn apply_fog(rgb: vec3<f32>, world_pos: vec3<f32>) -> vec3<f32> {
  let dist = length(world_pos - u.cam_pos.xyz);
  let fog_near = length(u.cam_pos.xyz) + 30.0;
  let fog_far = fog_near + 250.0;
  let fog = smoothstep(fog_near, fog_far, dist);
  return mix(rgb, vec3<f32>(0.04, 0.02, 0.03), fog);
}

// Khronos PBR Neutral tone mapping — VERBATIM port of THREE.NeutralToneMapping
// (renderer.toneMapping = NeutralToneMapping). Compresses highlights gracefully so bright
// metal/neon stay colored instead of clipping to white. This is the single most important
// match to three-scene.js's look.
fn neutral_tonemap(color_in: vec3<f32>) -> vec3<f32> {
  let StartCompression = 0.8 - 0.04;
  let Desaturation = 0.15;
  var color = color_in;
  let x = min(color.r, min(color.g, color.b));
  var offset = 0.04;
  if (x < 0.08) { offset = x - 6.25 * x * x; }
  color = color - vec3<f32>(offset);
  let peak = max(color.r, max(color.g, color.b));
  if (peak < StartCompression) { return color; }
  let d = 1.0 - StartCompression;
  let newPeak = 1.0 - d * d / (peak + d - StartCompression);
  color = color * (newPeak / peak);
  let g = 1.0 - 1.0 / (Desaturation * (peak - newPeak) + 1.0);
  return mix(color, vec3<f32>(newPeak), g);
}

// Final pixel transform — exposure 1.3 then neutral tonemap (renderer.toneMappingExposure
// = 1.3). Call this at the end of EVERY fragment shader, like three.js applies it to the
// whole framebuffer.
fn tonemap_final(rgb: vec3<f32>) -> vec3<f32> {
  return neutral_tonemap(rgb * 1.3);
}

// Envmap reflection (scene.environment) — mirrors three-scene.js's seeded CanvasTexture:
// dark base #050203 with ~30 random cyan/magenta/white/amber horizontal streaks. Metals
// (MeshStandardMaterial metalness>0) reflect this via IBL. Returns the raw reflected color;
// the tone-mapper handles any over-bright.
fn env_sample(N: vec3<f32>, V: vec3<f32>) -> vec3<f32> {
  let R = reflect(-V, N);
  // DARK base like three.js's envmap (#050203) so reflections don't wash the metal white —
  // the gold's brightness comes from the lights (see the combine below), the envmap only adds
  // COLORED reflection streaks (the cyan/magenta/amber/white bars) that sweep across the metal.
  var env = vec3<f32>(0.03, 0.02, 0.035);
  // Reflected neon rings — cyan up, magenta down.
  env = env + u.neon_color1.xyz * pow(max(R.y, 0.0), 1.5) * 1.0;
  env = env + u.neon_color2.xyz * pow(max(-R.y, 0.0), 1.5) * 1.0;
  // Colored bars at several angles (the envmap's random streaks) — broad so they read as
  // reflections sweeping around the curved rims, not pinpoint sparkles.
  let ang = atan2(R.z, R.x);
  env = env + u.neon_color1.xyz * pow(max(sin(ang * 2.0), 0.0), 8.0) * 0.7;
  env = env + u.neon_color2.xyz * pow(max(cos(ang * 3.0), 0.0), 10.0) * 0.6;
  env = env + vec3<f32>(1.0, 0.82, 0.45) * pow(max(sin(ang * 4.0 + 0.5), 0.0), 12.0) * 0.6; // amber
  env = env + vec3<f32>(1.0, 1.0, 1.0) * pow(max(cos(ang * 6.0), 0.0), 28.0) * 0.7;          // white
  // Faint horizon brightening.
  env = env + vec3<f32>(0.4, 0.4, 0.45) * pow(1.0 - abs(R.y), 4.0) * 0.3;
  return env;
}

// Fresnel-weighted env contribution for dielectric/diffuse surfaces (drum body, cards).
// Same shape as before but reads from the unscaled env_sample.
fn env_reflection(N: vec3<f32>, V: vec3<f32>) -> vec3<f32> {
  let env = env_sample(N, V);
  let fresnel = pow(1.0 - max(dot(N, V), 0.0), 2.2);
  let L = u.lighting;
  return env * fresnel * (0.22 + L * 0.55);
}

fn point_attenuation(dist: f32, cutoff: f32) -> f32 {
  var falloff = 1.0 / max(dist * dist, 0.01);
  if (cutoff > 0.0) {
    let ratio = dist / cutoff;
    let ratio2 = ratio * ratio;
    let pow4 = ratio2 * ratio2;
    falloff = falloff * pow(clamp(1.0 - pow4, 0.0, 1.0), 2.0);
  }
  return falloff;
}

fn add_point_light(N: vec3<f32>, world_pos: vec3<f32>, light_pos: vec3<f32>, color: vec3<f32>,
                   intensity: f32, range: f32) -> vec3<f32> {
  let to_light = light_pos - world_pos;
  let dist = length(to_light);
  let L = to_light / max(dist, 1e-4);
  let ndotl = max(dot(N, L), 0.0);
  return color * intensity * ndotl * point_attenuation(dist, range);
}

fn camera_light_direction(cam_pos: vec3<f32>) -> vec3<f32> {
  let to_target = -cam_pos;
  let forward = normalize(to_target);
  let right = normalize(cross(forward, vec3<f32>(0.0, 1.0, 0.0)));
  let offset_dist = length(to_target) * 0.6;
  let light_pos = cam_pos + right * offset_dist;
  return normalize(-light_pos);
}

// PBR shading matching three.js MeshStandardMaterial: diffuse (lambert) + specular
// (Blinn-Phong half-vector highlights) per light, split by metalness. Light directions
// are TOWARD the light (normalize(pos)) — three.js convention — NOT toward origin (the
// MSL port had this inverted, which left the floor and outward faces unlit).
fn shade_surface_metal(base: vec3<f32>, world_pos: vec3<f32>, world_normal: vec3<f32>, emissive: f32, metallic_in: f32) -> vec3<f32> {
  let L = u.lighting;
  let N = normalize(world_normal);
  let V = normalize(u.cam_pos.xyz - world_pos);

  let is_neon = step(1.5, emissive);
  let metallic = metallic_in * (1.0 - is_neon);
  let shininess = mix(12.0, 220.0, metallic);   // tight glossy highlights for polished metal

  var irradiance = vec3<f32>(0.0);
  var specular = vec3<f32>(0.0);

  // HemisphereLight(0xffffff, 0x333333) + AmbientLight — ambient, no specular.
  let hemi_w = dot(N, vec3<f32>(0.0, 1.0, 0.0)) * 0.5 + 0.5;
  irradiance = irradiance + mix(vec3<f32>(0.2), vec3<f32>(1.0), hemi_w) * u.hemi_i;
  irradiance = irradiance + u.amb_color.xyz * u.amb_i;

  let az = u.camera_az;
  // DirectionalLight 0xffeedd at (sin·100, 100, cos·100).
  {
    let Ld = normalize(vec3<f32>(sin(az) * 100.0, 100.0, cos(az) * 100.0));
    let nd = max(dot(N, Ld), 0.0);
    let c = vec3<f32>(1.0, 0.933, 0.867) * u.dir_i;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }
  // fillWhite (0,30,50).
  {
    let Ld = normalize(vec3<f32>(0.0, 30.0, 50.0)); let nd = max(dot(N, Ld), 0.0);
    let c = vec3<f32>(1.0) * u.fill_white_i;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }
  // fillAmber 0xffaa55 (-40,20,20).
  {
    let Ld = normalize(vec3<f32>(-40.0, 20.0, 20.0)); let nd = max(dot(N, Ld), 0.0);
    let c = vec3<f32>(1.0, 0.667, 0.333) * u.fill_amber_i;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }
  // fillPink 0xff66cc (40,20,20).
  {
    let Ld = normalize(vec3<f32>(40.0, 20.0, 20.0)); let nd = max(dot(N, Ld), 0.0);
    let c = vec3<f32>(1.0, 0.4, 0.8) * u.fill_pink_i;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }
  // fillFrontAmber orbiting az + PI/2.5.
  {
    let azo = az + 1.2566370614359172;
    let Ld = normalize(vec3<f32>(sin(azo) * 35.0, 22.0, cos(azo) * 35.0)); let nd = max(dot(N, Ld), 0.0);
    let c = vec3<f32>(1.0, 0.667, 0.333) * u.fill_front_i;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }
  // cameraLight — offset right of the camera, aimed at origin.
  {
    let to_t = -u.cam_pos.xyz;
    let fwd = normalize(to_t);
    let right = normalize(cross(fwd, vec3<f32>(0.0, 1.0, 0.0)));
    let lp = u.cam_pos.xyz + right * length(to_t) * 0.6;
    let Ld = normalize(lp - world_pos); let nd = max(dot(N, Ld), 0.0);
    let c = u.cam_light_color.xyz * u.cam_i;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }
  // PointLight1 cyan (-25,10,25) range 80 — diffuse + specular w/ attenuation.
  {
    let tl = vec3<f32>(-25.0, 10.0, 25.0) - world_pos; let d = length(tl); let Ld = tl / max(d, 1e-4);
    let att = point_attenuation(d, 80.0); let nd = max(dot(N, Ld), 0.0);
    let c = u.point_color1.xyz * u.neon_intensity * att;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }
  // PointLight2 magenta (25,-10,-25) range 80.
  {
    let tl = vec3<f32>(25.0, -10.0, -25.0) - world_pos; let d = length(tl); let Ld = tl / max(d, 1e-4);
    let att = point_attenuation(d, 80.0); let nd = max(dot(N, Ld), 0.0);
    let c = u.point_color2.xyz * u.neon_intensity * att;
    irradiance = irradiance + c * nd;
    specular = specular + c * pow(max(dot(N, normalize(Ld + V)), 0.0), shininess) * step(0.0001, nd);
  }

  // Local active-card LEDs + orbiting tracker LEDs (diffuse only — small accents).
  if (u.local_led1.w > 0.001) { irradiance = irradiance + add_point_light(N, world_pos, u.local_led1.xyz, u.led_color.xyz, u.local_led1.w, 15.0); }
  if (u.local_led2.w > 0.001) { irradiance = irradiance + add_point_light(N, world_pos, u.local_led2.xyz, u.led_color.xyz, u.local_led2.w, 15.0); }
  if (u.tracker_mask > 0.5) {
    irradiance = irradiance + add_point_light(N, world_pos, u.tracker0.xyz, u.led_color.xyz, u.tracker0.w, 4.0);
    irradiance = irradiance + add_point_light(N, world_pos, u.tracker1.xyz, u.led_color.xyz, u.tracker1.w, 4.0);
    irradiance = irradiance + add_point_light(N, world_pos, u.tracker2.xyz, u.led_color.xyz, u.tracker2.w, 4.0);
    irradiance = irradiance + add_point_light(N, world_pos, u.tracker3.xyz, u.led_color.xyz, u.tracker3.w, 4.0);
  }

  // --- Combine (MeshStandardMaterial metalness/roughness split) ---
  let envc = env_sample(N, V);
  // Dielectric (cards, drum body's non-metal part): lambert diffuse + a faint env sheen.
  let diffuse = base * irradiance * (1.0 - metallic);
  let dielec_spec = (specular * vec3<f32>(0.5) * 0.4 + envc * 0.08) * (1.0 - metallic);
  // METAL: gold stays gold because its BRIGHTNESS comes from the warm lights (base×irradiance,
  // as a lit body), tinted gold. The dark envmap then layers COLORED reflection streaks on top
  // (base×envc), and the direct lights add sharp gold hotspots. base×envc with a dark env keeps
  // it gold, not white.
  let metal_body = base * irradiance * 0.55;     // warm gold body, lit by the scene lights
  let metal_refl = base * envc * 2.0;            // colored reflection streaks (dark base → gold)
  let metal_hot  = specular * base * 3.0;        // sharp gold highlights
  let metal = (metal_body + metal_refl + metal_hot) * metallic;

  var lit = diffuse + dielec_spec + metal;

  if (emissive > 1.5) {
    let neon_c = mix(u.neon_color1.xyz, u.neon_color2.xyz, step(0.0, world_pos.y));
    lit = lit + neon_c * emissive * u.neon_intensity * 0.12;
  } else if (emissive > 0.01) {
    lit = lit + base * emissive * u.neon_emissive * 0.35;
  }

  if (u.active_slot >= 0.0 && L > 0.25) {
    let cycle = (sin(u.time * 1.5) + 1.0) * 0.5;
    let accent_mix = mix(u.active_accent.xyz, u.active_bg.xyz, cycle);
    lit = mix(lit, lit * accent_mix * 1.35, L * 0.30);
  }

  // Return LINEAR. Each fragment applies tonemap_final() (NeutralToneMapping + exposure).
  return lit;
}

// Back-compat wrapper for shaders that haven't been updated to pass metalness yet
// (cards / floor / tracker). Cards = 0 (painted paper), floor = 0.4 (per three-scene.js),
// tracker = 0 (pure emitter — its fs_main bypasses shade_surface anyway).
fn shade_surface(base: vec3<f32>, world_pos: vec3<f32>, world_normal: vec3<f32>, emissive: f32) -> vec3<f32> {
  return shade_surface_metal(base, world_pos, world_normal, emissive, 0.0);
}
