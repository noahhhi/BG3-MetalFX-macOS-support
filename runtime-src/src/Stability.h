#pragma once
#include <atomic>
// One strength applies to the next completed configuration. No spatial gain:
// the result is a convex combination of this sample and bounded history.
inline std::atomic<float> bg3Stability{0};
// Optional static-scene sample integration. Zero takes the original shader,
// resource layout and history path, including for older replay captures.
inline std::atomic<float> bg3ResolveWeight{0};
inline constexpr const char *kStabilityMSL = R"MSL(#include <metal_stdlib>
using namespace metal;
float3 nearestPacked(float3 c) {
    c=clamp(c,0.f,float3(65024.f,65024.f,64512.f));
    float3 power=as_type<float3>(as_type<uint3>(max(c,0x1p-14f)) & 0x7f800000u);
    float3 step=power*float3(0x1p-6f,0x1p-6f,0x1p-5f);
    return rint(c/step)*step;
}
struct Tuning {float2 motion; float strength; uint reset;};
kernel void preserveDetail(
    texture2d<float,access::read> current [[texture(0)]],
    texture2d<float,access::write> output [[texture(1)]],
    depth2d<float,access::read> depth [[texture(2)]],
    texture2d<float,access::read> velocity [[texture(3)]],
    texture2d<float,access::sample> previous [[texture(4)]],
    texture2d<float,access::write> next [[texture(5)]],
    constant Tuning &t [[buffer(0)]],uint2 p [[thread_position_in_grid]]) {
    const uint2 outSize=uint2(output.get_width(),output.get_height());
    if(any(p>=outSize))return;
    const uint2 inSize=uint2(depth.get_width(),depth.get_height());
    const uint2 q=min((p*2+1)*inSize/(2*outSize),inSize-1);
    const float z=depth.read(q);
    float3 color=max(0.0f,current.read(p).rgb);
    const float2 flow=velocity.read(q).xy*t.motion;
    const float2 pos=float2(p)+.5f+flow;
    if(!t.reset && z>0 && all(pos>=.5f) && all(pos<=float2(outSize)-.5f)) {
        constexpr sampler s(coord::pixel,filter::linear,address::clamp_to_edge);
        float4 older=previous.sample(s,pos,level(0));
        const float rangeDiff=abs(older.w-z)/max(max(z,older.w),.0001f);
        const float depthTrust=1.f-smoothstep(.007f,.032f,rangeDiff);
        const float3 relative=abs(color-older.rgb)/(max(color,older.rgb)+.06f);
        const float colorTrust=1.f-smoothstep(.06f,.32f,max3(relative.x,relative.y,relative.z));
        const float velocityTrust=1.f-smoothstep(.10f,1.6f,length(flow));
        const float amount=t.strength*depthTrust*colorTrust*velocityTrust;
        if (amount>0 && all(isfinite(older))) {
            float3 low=color,high=color;
            for(int i=0;i<4;++i) {
                const int2 d=(i&1)?int2(0,1):int2(1,0);
                const uint2 k=uint2(clamp(int2(p)+(i<2?d:-d),int2(0),int2(outSize)-1));
                float3 c=current.read(k).rgb;
                low=min(low,c);high=max(high,c);
            }
            float3 clipped=clamp(older.rgb,low,high);
            color=mix(color,clipped,amount);
        }
    }
    next.write(float4(color,z),p);
    output.write(float4(nearestPacked(color),1),p);
}
struct SampleTuning {
    float2 motion;
    float strength;
    uint reset;
    float2 jitter;
    float resolve;
    float maxSpeed;
};
inline float3 toCoverageYCoCg(float3 rgb) {
    const float rb=(rgb.r+rgb.b)*.5f;
    return float3((rb+rgb.g)*.5f,(rgb.r-rgb.b)*.5f,(rgb.g-rb)*.5f);
}
inline float3 fromCoverageYCoCg(float3 value) {
    const float rb=value.x-value.z;
    return float3(rb+value.y,value.x+value.z,rb-value.y);
}
inline float3 softLobes(texture2d<float,access::read> reconstructed,int2 p,int2 dims,float3 color) {
    constexpr float3 Y=float3(.2126f,.7152f,.0722f);
    const float y=dot(color,Y);
    float best=0.f, move=0.f;
    for(uint axis=0;axis<2;++axis){
        const int2 d=axis==0 ? int2(1,0) : int2(0,1);
        float l=dot(reconstructed.read(uint2(clamp(p-d,int2(0),dims-1))).rgb,Y);
        float r=dot(reconstructed.read(uint2(clamp(p+d,int2(0),dims-1))).rgb,Y);
        float lo=min(l,r),hi=max(l,r),span=hi-lo;
        float correction=clamp(y,lo,hi)-y;
        float support=smoothstep(.08f,.28f,span/(hi+.04f))*
            (1.f-smoothstep(.10f,.38f,abs(correction)/(span+.0001f)));
        if(support>0.f && abs(correction)>0.f){
            const int2 side=abs(l-y)<abs(r-y)?-d:d;
            const float next=dot(reconstructed.read(uint2(clamp(p+2*side,int2(0),dims-1))).rgb,Y);
            const float nearest=side.x+side.y<0?l:r;
            support*=1.f-smoothstep(.06f,.24f,abs(next-nearest)/(span+.0001f));
            const float amount=clamp(correction,-.075f*(y+.025f),.075f*(y+.025f))*support;
            if(abs(amount)>best){move=amount;best=abs(move);}
        }
    }
    const float target=max(0.f,y+move);
    if(y<.00001f) return color;
    return color*clamp(target/y,.88f,1.12f);
}
kernel void preserveSamples(
    texture2d<float,access::read> current [[texture(0)]],
    texture2d<float,access::write> output [[texture(1)]],
    depth2d<float,access::sample> depth [[texture(2)]],
    texture2d<float,access::sample> velocity [[texture(3)]],
    texture2d<float,access::sample> previous [[texture(4)]],
    texture2d<float,access::write> next [[texture(5)]],
    texture2d<float,access::sample> source [[texture(6)]],
    texture2d<float,access::read_write> integral [[texture(7)]],
    texture2d<float,access::read> class5 [[texture(8)]],
    constant SampleTuning &t [[buffer(0)]],uint2 p [[thread_position_in_grid]]) {
    const uint2 outSize=uint2(output.get_width(),output.get_height());
    if(any(p>=outSize))return;
    const uint2 inSize=uint2(depth.get_width(),depth.get_height());
    const uint2 q=min((p*2+1)*inSize/(2*outSize),inSize-1);
    const float z=depth.read(q);
    float3 color=max(0.0f,current.read(p).rgb);
    const float2 flow=velocity.read(q).xy*t.motion;
    const float2 pos=float2(p)+.5f+flow;
    if (dot(flow,flow) >= 1.6f*1.6f) {
        next.write(float4(color,z),p);
        integral.write(float4(0.f),p);
        color=nearestPacked(softLobes(current,int2(p),int2(outSize),color));
        output.write(float4(color,1.f),p);
        return;
    }
    float3 low=color,high=color;
    float3 boundedPrior=color;
    float priorWeight=0.f;
    float still=0;
    if(!t.reset && z>0 && all(pos>=.5f) && all(pos<=float2(outSize)-.5f)) {
        constexpr sampler s(coord::pixel,filter::linear,address::clamp_to_edge);
        float4 older=previous.sample(s,pos,level(0));
        const float rangeDiff=abs(older.w-z)/max(max(z,older.w),.0001f);
        const float depthTrust=1.f-smoothstep(.007f,.032f,rangeDiff);
        const float3 relative=abs(color-older.rgb)/(max(color,older.rgb)+.06f);
        const float delta=max3(relative.x,relative.y,relative.z);
        const float colorTrust=1.f-smoothstep(.06f,.32f,delta);
        const float speed=length(flow);
        const float velocityTrust=1.f-smoothstep(.10f,1.6f,speed);
        const float amount=t.strength*depthTrust*colorTrust*velocityTrust;
        if(all(isfinite(older))) {
            still=(1.f-smoothstep(.012f,t.maxSpeed,speed))*
                  (1.f-smoothstep(.12f,.40f,delta));
            if(still>0 && rangeDiff>.012f) {
                float mn=z,mx=z;
                for (uint i=0;i<4;++i) {
                    const int2 d=(i&1)?int2(0,1):int2(1,0);
                    const uint2 k=uint2(clamp(int2(q)+(i<2?d:-d),int2(0),int2(inSize)-1));
                    float dist=depth.read(k);
                    if (length(velocity.read(k).xy*t.motion)>t.maxSpeed || dist<=0)still=0;
                    mn=min(mn,dist);
                    mx=max(mx,dist);
                }
                float gap=abs(older.w-clamp(older.w,mn,mx))/max(older.w,.0001f);
                still*=1.f-smoothstep(.007f,.018f,gap);
            }
            if(amount>0 || still>0) {
                bool tagged=false;
                if (class5.get_width()==inSize.x && class5.get_height()==inSize.y)
                    tagged=class5.read(q).r>.5f;
                float3 loYC=toCoverageYCoCg(color), hiYC=loYC;
                for(int i=0;i<4;++i) {
                    const int2 d=(i&1)?int2(0,1):int2(1,0);
                    const uint2 k=uint2(clamp(int2(p)+(i<2?d:-d),int2(0),int2(outSize)-1));
                    float3 c=current.read(k).rgb;
                    low=min(low,c);high=max(high,c);
                    if(tagged) {
                        const float3 yc=toCoverageYCoCg(c);
                        loYC=min(loYC,yc);hiYC=max(hiYC,yc);
                    }
                }
                boundedPrior=clamp(older.rgb,low,high);
                if(tagged) {
                    const float3 historyYC=clamp(toCoverageYCoCg(older.rgb),loYC,hiYC);
                    boundedPrior=clamp(fromCoverageYCoCg(historyYC),low,high);
                }
                priorWeight=amount;
                color=mix(color,boundedPrior,amount);
            }
        }
    }
    next.write(float4(color,z),p);
    float4 accumulated=0;
    if(still>0) {
        const float2 scale=float2(outSize)/float2(inSize);
        const float2 center=(float2(p)+.5f)/scale+t.jitter;
        const int2 base=int2(floor(center-.5f));
        const float2 offset=(float2(base)+.5f-center)*scale;
        float2 w0=1.f-smoothstep(float2(.20f),float2(.80f),abs(offset));
        float2 w1=1.f-smoothstep(float2(.20f),float2(.80f),abs(offset+scale));
        w0=select(w0,float2(0),base<0); w1=select(w1,float2(0),base+1>=int2(inSize));
        const float2 coverage=w0+w1;
        const float mass=coverage.x*coverage.y;
        constexpr sampler linearColor(coord::pixel,filter::linear,address::clamp_to_edge);
        const float2 uv=float2(base)+.5f+w1/max(.00001f,coverage);
        const float3 sample=source.sample(linearColor,uv,level(0)).rgb;
        const float3 sum=mass*sample;
        constexpr sampler taps(coord::normalized,filter::nearest,address::clamp_to_edge);
        const float2 footprint=(float2(base)+1.f)/float2(inSize);
        const float4 vx=velocity.gather(taps,footprint,int2(0),component::x)*t.motion.x;
        const float4 vy=velocity.gather(taps,footprint,int2(0),component::y)*t.motion.y;
        const float4 dz=depth.gather(taps,footprint);
        if(all(dz>0.f) && all(vx*vx+vy*vy<=t.maxSpeed*t.maxSpeed) &&
           all(isfinite(sample)) && all(sample>=0.f)){
            const float4 history=integral.read(p);
            const float oldMass=clamp(history.w,0.f,24.f);
            const float total=oldMass+mass;
            if(total>0 && all(isfinite(history))){
                const float3 mean=(history.rgb*oldMass+sum)/total;
                const float3 delta=abs(mean-color)/(max(mean,color)+.06f);
                const float contrast=max3(delta.x,delta.y,delta.z);
                if(oldMass<3.f || contrast<.42f) {
                    accumulated=float4(min(mean,65504.f),min(total,24.f));
                    const float readiness=total;
                    const float acceptance=smoothstep(3.f,7.f,readiness)*
                        (1.f-smoothstep(.12f,.42f,contrast));
                    float3 estimate=clamp(mean,low,high);
                    color=mix(color,estimate,t.resolve*still*acceptance);
                }
            }
        }
    }
    integral.write(accumulated,p);
    color=softLobes(current,int2(p),int2(outSize),color);
    if (!t.reset && z > 0.f && all(isfinite(flow)) && dot(flow,flow) < .16f &&
        class5.get_width() == inSize.x && class5.get_height() == inSize.y) {
        bool hairSite=class5.read(q).r>.5f;
        if (!hairSite) {
            for (int j=0;j<9;++j) {
                if (j==4) continue;
                const int2 step5=int2(j%3-1,j/3-1);
                uint2 spot=uint2(clamp(int2(q)+step5,int2(0),int2(inSize)-1));
                hairSite=hairSite || class5.read(spot).r>.5f;
            }
        }
        if (hairSite) {
            float3 rgb[9];
            float y[9];
            for (int k=0;k<9;++k) {
                int2 tap=int2(k%3-1,k/3-1);
                uint2 site=uint2(clamp(int2(p)+tap,int2(0),int2(outSize)-1));
                rgb[k]=max(0.f,current.read(site).rgb);
                float l=dot(rgb[k],float3(.2126f,.7152f,.0722f));
                y[k]=l/(1.f+l);
            }
            float4 tl=float4(y[0],y[1],y[3],y[4]);
            float4 tr=float4(y[1],y[2],y[4],y[5]);
            float4 bl=float4(y[3],y[4],y[6],y[7]);
            float4 br=float4(y[4],y[5],y[7],y[8]);
            float4 dx=(tr-tl)+(br-bl), dy=(bl-tl)+(br-tr);
            float u=dot(dx,dx)-dot(dy,dy), v=2.f*dot(dx,dy);
            float norm=max(abs(u),abs(v));
            if (norm>1e-6f) {
                float4 w=max(float4(0.f),float4(u,-u,-v,v)/norm);
                w*=w;
                w*=w;
                w*=.5f/dot(w,float4(1.f));
                float3 tangent=w.x*(rgb[1]+rgb[7])+w.y*(rgb[3]+rgb[5])+
                               w.z*(rgb[0]+rgb[8])+w.w*(rgb[2]+rgb[6]);
                float keep=(1.f-smoothstep(.08f,.40f,length(flow)));
                color=mix(color,tangent,.15f*keep);
            }
        }
    }
    output.write(float4(nearestPacked(color),1),p);
}
)MSL";
