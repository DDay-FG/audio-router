#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdint.h>
typedef struct AudioMeter AudioMeter;
AudioMeter *meterCreate(void);
void meterDestroy(AudioMeter *meter);
uint64_t meterCallbacks(AudioMeter *meter);
uint64_t meterFrames(AudioMeter *meter);
float meterPeak(AudioMeter *meter);
uint64_t meterInvalidBuffers(AudioMeter *meter);
void routeAudio(const AudioBufferList *input, AudioBufferList *output, uint32_t inputStart, AudioMeter *meter);

OSStatus routerCreateIOProc(AudioDeviceID device, uint32_t inputStart, AudioMeter *meter, AudioDeviceIOProcID *proc);

int routerProcessPath(int pid,char *buffer,uint32_t size);
