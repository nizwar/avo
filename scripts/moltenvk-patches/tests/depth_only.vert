#version 450
// The depth pass of a leaf in the wind. Each step is used once, so
// SPIRV-Cross writes them as one long expression.
layout(push_constant) uniform Push { mat4 clip; mat4 model; vec4 wind; vec4 bend; } push;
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
    vec3 moved = rest.xyz + sway * 0.71;
    place = push.clip[0] * moved.x + push.clip[1] * moved.y + push.clip[2] * moved.z + push.clip[3];
    gl_Position = place;
}
