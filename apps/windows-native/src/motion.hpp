#pragma once
#include "native.hpp"
#include <d2d1.h>
#include <algorithm>
#include <cmath>

namespace ws::motion {
constexpr int Quick=140, Swap=220, Glide=200, Freeze=90;
constexpr int CardEnter=100, Restack=280, CardExit=360, StackGutter=12;
constexpr int RowOut=120, RowDelay=35, RowIn=150;
constexpr UINT_PTR TimerId=0x5753;

using Ease=double(*)(double);
inline double Linear(double t) { return std::clamp(t,0.,1.); }
inline double EaseInOutSine(double t) { return (1-std::cos(3.14159265358979323846*Linear(t)))/2; }
inline double EaseOutCubic(double t) { const double u=1-Linear(t); return 1-u*u*u; }
inline double EaseInCubic(double t) { return 1-EaseOutCubic(1-t); }
inline double EaseOutBack(double t) {
    constexpr double overshoot=1.70158;
    const double u=Linear(t)-1;
    return 1+(overshoot+1)*u*u*u+overshoot*u*u;
}
inline double Bezier(double t,double x1,double y1,double x2,double y2) {
    const auto at=[](double s,double a,double b) {
        const double u=1-s;
        return 3*u*u*s*a+3*u*s*s*b+s*s*s;
    };
    double lo=0,hi=1,s=t;
    for (int i=0;i<24;++i) {
        s=(lo+hi)/2;
        if (at(s,x1,x2)<t) lo=s; else hi=s;
    }
    return at(s,y1,y2);
}
inline double RowOutBezier(double t) { return Bezier(t,.32,0,.67,0); }
inline double RowInBezier(double t) { return Bezier(t,.33,1,.68,1); }
inline double Mix(double from,double to,double t) { return from+(to-from)*t; }
inline LONG Round(double value) { return LONG(std::nearbyint(value)); } // ties to even
inline RECT RoundEdges(double l,double t,double r,double b) {
    const auto left=Round(l),top=Round(t);
    return {left,top,std::max(left,Round(r)),std::max(top,Round(b))};
}
inline D2D1_COLOR_F MixColor(D2D1_COLOR_F from,D2D1_COLOR_F to,double t) {
    return {float(Mix(from.r,to.r,t)),float(Mix(from.g,to.g,t)),float(Mix(from.b,to.b,t)),
        float(Mix(from.a,to.a,t))};
}
inline bool Enabled() {
    BOOL enabled=TRUE;
    SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION,0,&enabled,0);
    return enabled!=FALSE;
}
inline double Time() { return Milliseconds(Clock{}); }

struct Tween {
    double value{}, from{}, to{}, started{};
    int duration{};
    Ease ease{Linear};
    bool active{}, onFirstFrame{};

    Tween()=default;
    explicit Tween(double initial) : value(initial),from(initial),to(initial) {}
    void Snap(double target) { value=from=to=target; active=onFirstFrame=false; }
    void Start(double target,int ms,Ease curve,double now,bool animate=true,bool firstFrame=false) {
        if (!animate || value==target || ms<=0) { Snap(target); return; }
        if (target==to && active) return;
        from=value;
        to=target;
        duration=ms;
        ease=curve;
        started=now;
        active=true;
        onFirstFrame=firstFrame;
    }
    void Tick(double now) {
        if (!active) return;
        if (onFirstFrame) { started=now; onFirstFrame=false; }
        const double progress=Linear((now-started)/duration);
        if (progress==1) Snap(to);
        else value=Mix(from,to,ease(progress));
    }
};

struct RectangleTween {
    RECT current{}, from{}, to{};
    Tween amount;
    static double EaseProgress(double t) { return t+.5*t*t*(1-t); }
    void Retarget(RECT origin,RECT target,double now,bool animate=true,int ms=Glide,Ease curve=EaseProgress) {
        from=amount.active && Width(current)>2 && Height(current)>2 ? current : origin;
        to=target;
        current=from;
        amount.Snap(0);
        amount.Start(1,ms,curve,now,animate && !EqualRect(&from,&to));
        if (!amount.active) current=to;
    }
    void Tick(double now) {
        amount.Tick(now);
        if (!amount.active) { current=to; return; }
        const float p=std::clamp(float(amount.value),0.f,1.2f);
        const auto edge=[p](LONG a,LONG b) { return float(a)+(float(b)-float(a))*p; };
        current=RoundEdges(edge(from.left,to.left),edge(from.top,to.top),
            edge(from.right,to.right),edge(from.bottom,to.bottom));
    }
};

inline POINT CardExitTarget(RECT work,RECT box,bool right) {
    const LONG overshoot=std::max(16,Width(box)/6);
    return {right ? work.right+overshoot : work.left-Width(box)-overshoot,box.top};
}
// The native card has four corner anchors. Shipped corner entrances travel from below,
// limited by the work area, including for the top corners.
inline POINT CardEnterOrigin(RECT work,RECT box,int gutter) {
    return {box.left,std::min(work.bottom-Height(box),box.top+LONG(std::max(0,gutter)))};
}
inline POINT Interpolate(POINT from,POINT to,double p) {
    return {Round(Mix(from.x,to.x,p)),Round(Mix(from.y,to.y,p))};
}
inline double CardExitOpacity(double p) { return 1-Linear(p); }
inline bool SwapRow(unsigned before,unsigned after,bool allowed) { return allowed && before && before!=after; }
struct RowFrame { double y,opacity; };
inline RowFrame RowLeaving(double elapsed) {
    const double p=elapsed>=RowOut ? 1 : RowOutBezier(Linear(elapsed/RowOut));
    return {7*p,1-p};
}
inline RowFrame RowArriving(double elapsed) {
    if (elapsed<=RowDelay) return {-6,0};
    const double p=elapsed>=RowDelay+RowIn ? 1 : RowInBezier((elapsed-RowDelay)/RowIn);
    return {-6*(1-p),p};
}

// One timer per animated surface. No timer runs while its surface is at rest.
class FrameTimer {
public:
    FrameTimer()=default;
    FrameTimer(const FrameTimer&)=delete;
    FrameTimer& operator=(const FrameTimer&)=delete;
    ~FrameTimer() { Sync(nullptr,false); }
    void Sync(HWND window,bool active) {
        if (active && !window_ && window && SetTimer(window,TimerId,8,nullptr)) {
            window_=window;
            ++count_;
        } else if (!active && window_) {
            KillTimer(window_,TimerId);
            window_=nullptr;
            --count_;
        }
    }
    static unsigned ActiveCount() { return count_; }
private:
    HWND window_{};
    inline static thread_local unsigned count_{};
};
}
