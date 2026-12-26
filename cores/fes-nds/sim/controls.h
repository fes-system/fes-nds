// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <SDL.h>

// SDL events are pumped many times per simulated frame. A press that ends
// between guest samples still lasts one guest frame. Held inputs repeat.
class Controls {
    unsigned held = 0, taps = 0;
    bool down = false, tapped = false;
    int x = 0, y = 0;

    void pointer(bool pressed, int px, int py) {
        const bool inside = pressed && px >= 0 && px < 512 && py >= 384 && py < 768;
        tapped |= inside && !down;
        down = inside;
        if (down) {
            x = px/2;
            y = py/2-192;
        }
    }

public:
    bool quit = false, paused = false, step = false;

    void event(const SDL_Event& e) {
        switch (e.type) {
        case SDL_QUIT:
            quit = true;
            break;
        case SDL_WINDOWEVENT:
            if (e.window.event == SDL_WINDOWEVENT_FOCUS_LOST) {
                held = taps = 0;
                down = tapped = false;
            }
            break;
        case SDL_KEYUP:
        case SDL_KEYDOWN: {
            if (e.key.repeat) break;
            auto key = e.key.keysym.scancode;
            if (e.type == SDL_KEYDOWN) {
                if (key == SDL_SCANCODE_ESCAPE) quit = true;
                if (key == SDL_SCANCODE_SPACE) { paused = !paused; step = false; }
                if (key == SDL_SCANCODE_PERIOD) paused = step = true;
            }
            constexpr SDL_Scancode keys[] = {
                SDL_SCANCODE_Z, SDL_SCANCODE_X, SDL_SCANCODE_BACKSPACE, SDL_SCANCODE_RETURN,
                SDL_SCANCODE_RIGHT, SDL_SCANCODE_LEFT, SDL_SCANCODE_UP, SDL_SCANCODE_DOWN,
                SDL_SCANCODE_W, SDL_SCANCODE_Q, SDL_SCANCODE_A, SDL_SCANCODE_S,
                SDL_SCANCODE_L, SDL_SCANCODE_M
            };
            for (int i = 0; i < 14; ++i) if (key == keys[i]) {
                if (e.type == SDL_KEYDOWN) {
                    held |= 1u << i;
                    taps |= 1u << i;
                } else held &= ~(1u << i);
            }
            break;
        }
        case SDL_MOUSEBUTTONDOWN:
        case SDL_MOUSEBUTTONUP:
            if (e.button.button == SDL_BUTTON_LEFT)
                pointer(e.type == SDL_MOUSEBUTTONDOWN, e.button.x, e.button.y);
            break;
        case SDL_MOUSEMOTION:
            pointer(e.motion.state & SDL_BUTTON_LMASK, e.motion.x, e.motion.y);
            break;
        }
    }

    void poll() {
        SDL_Event e;
        while (SDL_PollEvent(&e)) event(e);
    }

    template<class Machine> void sample(Machine& m) {
        unsigned mask = held | taps;
        taps = 0;
        step = false;
        m.dut.keys = mask & 0xfff;
        m.dut.lid_closed = (mask >> 12) & 1;
        m.blowing = mask & 0x2000;
        m.dut.pen_down = down || tapped;
        tapped = false;
        if (m.dut.pen_down) {
            m.dut.touch_x = m.image.adc(0,x);
            m.dut.touch_y = m.image.adc(1,y);
        }
    }
};
