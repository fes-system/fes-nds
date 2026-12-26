// SPDX-License-Identifier: GPL-3.0-or-later
#include "controls.h"
#include <cassert>
#include <iostream>

struct Guest {
    struct {
        unsigned keys, touch_x, touch_y;
        bool pen_down, lid_closed;
    } dut{};
    struct {
        unsigned adc(int axis, int pixel) { return axis*1000 + pixel; }
    } image;
    bool blowing;
};

int main() {
    Guest guest;
    auto& p = guest.dut;
    Controls host;
    auto key = [&](SDL_Scancode code, bool down, bool repeat = false) {
        SDL_Event e{};
        e.type = down ? SDL_KEYDOWN : SDL_KEYUP;
        e.key.keysym.scancode = code;
        e.key.repeat = repeat;
        host.event(e);
    };
    auto button = [&](int x, int y, bool down) {
        SDL_Event e{};
        e.type = down ? SDL_MOUSEBUTTONDOWN : SDL_MOUSEBUTTONUP;
        e.button.button = SDL_BUTTON_LEFT;
        e.button.x = x;
        e.button.y = y;
        host.event(e);
    };
    key(SDL_SCANCODE_Z,true);
    key(SDL_SCANCODE_Z,false);
    key(SDL_SCANCODE_RETURN,true);
    key(SDL_SCANCODE_L,true);
    key(SDL_SCANCODE_M,true);
    button(511,767,true);
    button(511,767,false);
    host.sample(guest);
    assert(p.keys == 9 && p.lid_closed && guest.blowing);
    assert(p.pen_down && p.touch_x == 255 && p.touch_y == 1191);
    button(16,383,true);
    host.sample(guest);
    assert(p.keys == 8 && !p.pen_down);
    button(0,384,true);
    host.sample(guest);
    assert(p.pen_down && !p.touch_x && p.touch_y == 1000);
    SDL_Event e{};
    e.type = SDL_MOUSEMOTION;
    e.motion.state = SDL_BUTTON_LMASK;
    e.motion.x = 128;
    e.motion.y = 512;
    host.event(e);
    host.sample(guest);
    host.sample(guest);
    assert(p.pen_down && p.touch_x == 64 && p.touch_y == 1064);
    e.motion.x = 150;
    host.event(e);
    button(150,512,false);
    host.sample(guest);
    assert(!p.pen_down);
    button(200,720,true);
    e.type = SDL_WINDOWEVENT;
    e.window.event = SDL_WINDOWEVENT_FOCUS_LOST;
    host.event(e);
    host.sample(guest);
    assert(!p.keys && !p.lid_closed && !guest.blowing && !p.pen_down);
    key(SDL_SCANCODE_SPACE,true);
    key(SDL_SCANCODE_SPACE,true,true);
    assert(host.paused && !host.step);
    key(SDL_SCANCODE_PERIOD,true);
    assert(host.paused && host.step);
    host.sample(guest);
    assert(host.paused && !host.step);
    key(SDL_SCANCODE_ESCAPE,true);
    assert(host.quit);
    std::cout << "PASS between-frame taps, held inputs, stylus drag, focus loss and stepping\n";
}
