// SPDX-FileCopyrightText: 2022-2026 TII (SSRC) and the Ghaf contributors
// SPDX-License-Identifier: Apache-2.0
#include <SDL.h>
#include <alsa/asoundlib.h>
#include <math.h>
#include <unistd.h>

static void chime(void)
{
    snd_pcm_t *device;
    int err = snd_pcm_open(&device, "default", SND_PCM_STREAM_PLAYBACK, 0);
    if (err < 0) {
        SDL_Log("Playback unavailable: %s", snd_strerror(err));
        return;
    }
    Sint16 pcm[24000][2];
    for (int i = 0; i < 24000; i++) {
        double t = i / 48000.0;
        pcm[i][0] = pcm[i][1] = 3600 * sin(2 * M_PI * t) * sin(2 * M_PI * (i < 12000 ? 660 : 880) * t);
    }
    err = snd_pcm_set_params(device, SND_PCM_FORMAT_S16_LE, SND_PCM_ACCESS_RW_INTERLEAVED,
                             2, 48000, 0, 100000);
    if (err >= 0)
        err = snd_pcm_writei(device, pcm, 24000);
    if (err != 24000)
        SDL_Log("Incomplete playback: %d", err);
    else
        snd_pcm_drain(device);
    snd_pcm_close(device);
}

int main(void)
{
    if (getuid() == 0 || SDL_Init(SDL_INIT_VIDEO) != 0)
        goto failed;
    SDL_Window *window = SDL_CreateWindow("Yocto Chime — click to replay", SDL_WINDOWPOS_CENTERED,
                                           SDL_WINDOWPOS_CENTERED, 420, 220, 0);
    if (!window)
        goto failed;
    SDL_Renderer *renderer = SDL_CreateRenderer(window, -1, SDL_RENDERER_SOFTWARE);
    if (!renderer)
        goto failed;
    SDL_Log("Yocto Chime running on %s as uid %u", SDL_GetCurrentVideoDriver(), getuid());
    SDL_Event event = { 0 };
    do {
        if (event.type == SDL_QUIT || (event.type == SDL_KEYDOWN && event.key.keysym.sym == SDLK_ESCAPE))
            break;
        SDL_SetRenderDrawColor(renderer, 17, 30, 48, 255);
        SDL_RenderClear(renderer);
        for (int i = 0; i < 35; i++) {
            int height = 6 + 120 * fabs(sin(i * 0.63) * sin(i * M_PI / 34));
            SDL_Rect bar = { 37 + 10 * i, 110 - height / 2, 6, height };
            SDL_SetRenderDrawColor(renderer, 64, 224 - 2 * i, 176 + 2 * i, 255);
            SDL_RenderFillRect(renderer, &bar);
        }
        SDL_RenderPresent(renderer);
        if (!event.type || event.type == SDL_MOUSEBUTTONDOWN || event.type == SDL_KEYDOWN)
            chime();
    } while (SDL_WaitEvent(&event));
    SDL_Quit();
    return 0;
failed:
    SDL_Log("Cannot open Yocto Chime: %s", SDL_GetError());
    return 1;
}
