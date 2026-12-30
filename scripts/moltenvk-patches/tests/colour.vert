#version 450
// The colour pass of the same leaf: the same sum, but the shading uses its
// steps too, so SPIRV-Cross gives them variables of their own. Drawn where
// the depth is equal, it must land on it.
layout(push_constant) uniform Push { mat4 clip; mat4 model; vec4 wind; vec4 bend; } push;
layout(location = 0) out vec4 shade;
invariant gl_Position;

vec3 corner() {
    int leaf = gl_VertexIndex / 3, point = gl_VertexIndex % 3;
    vec2 root = vec2(leaf % 24, leaf / 24) * 0.083 - 0.95;
    return vec3(root + vec2(point == 1 ? 0.081 : 0.013, point == 2 ? 0.079 : 0.017), 0.1 + 0.003 * float(leaf % 7) * float(point + 1));
}

void main() {
    vec3 position = corner();
    vec4 place;
    vec4 rest = push.model * vec4(position, 1.0);
    vec3 sway = push.wind.xyz * (sin(push.wind.w + dot(rest.xyz, push.bend.xyz)) * (position.y + 1.0));
    vec3 bent = sway * 0.71;
    vec3 moved = rest.xyz + bent;
    vec4 across = push.clip[0] * moved.x;
    vec4 up = push.clip[1] * moved.y;
    vec4 away = push.clip[2] * moved.z;
    place = across + up + away + push.clip[3];
    shade = vec4(normalize(moved + bent) * 0.25 + 0.75, dot(across + up, away));
    gl_Position = place;
}
