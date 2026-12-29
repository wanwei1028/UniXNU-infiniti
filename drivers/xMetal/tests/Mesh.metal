// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

struct Payload { float4 color; };
struct Vertex { float4 position [[position]]; float4 color; };
using Triangle = mesh<Vertex,void,3,1,topology::triangle>;
constant bool green [[function_constant(3)]];

[[object, max_total_threads_per_threadgroup(1)]]
void makeGrid(object_data Payload &p [[payload]], mesh_grid_properties grid)
{
    p.color = green ? float4(0,1,0,1) : float4(1,0,0,1);
    grid.set_threadgroups_per_grid(uint3(1));
}

[[mesh, max_total_threads_per_threadgroup(3)]]
void makeTriangle(Triangle out, const object_data Payload &p [[payload]],
                  uint i [[thread_index_in_threadgroup]])
{
    if (!i) out.set_primitive_count(1);
    float2 xy(i == 1 ? 3 : -1, i == 2 ? 3 : -1);
    out.set_vertex(i, Vertex{float4(xy,0,1),p.color});
    out.set_index(i,i);
}

fragment float4 meshColor(Vertex v [[stage_in]]) { return v.color; }

[[object, max_total_threads_per_threadgroup(1)]]
void makePair(object_data Payload &p [[payload]], mesh_grid_properties grid)
{
    p.color=float4(1,0,0,1);
    grid.set_threadgroups_per_grid(uint3(2,1,1));
}

using Quad=mesh<Vertex,void,6,2,topology::triangle>;
[[mesh, max_total_threads_per_threadgroup(6)]]
void makeQuads(Quad out,const object_data Payload &p [[payload]],
               uint i [[thread_index_in_threadgroup]],uint3 group [[threadgroup_position_in_grid]])
{
    if (!i) out.set_primitive_count(2);
    float x=float(group.x)+(i==0 || i==2 || i==4 ? -1.0f : 0.0f);
    float y=i>=2 && i!=3 ? 1.0f : -1.0f;
    out.set_vertex(i,Vertex{float4(x,y,0,1),group.x ? p.color.grba : p.color});
    out.set_index(i,5-i);
}

kernel void plus17(device const uint *a [[buffer(0)]], device uint *b [[buffer(1)]],
                   uint i [[thread_position_in_grid]]) { b[i] = a[i]+17; }
