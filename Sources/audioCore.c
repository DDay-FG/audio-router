#include "audioCore.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <libproc.h>
struct AudioMeter { _Atomic(uint64_t) callbacks, frames, invalid; _Atomic(uint32_t) peak; };
AudioMeter *meterCreate(void) { return calloc(1,sizeof(AudioMeter)); }
void meterDestroy(AudioMeter *m) { free(m); }
uint64_t meterCallbacks(AudioMeter *m) { return atomic_load_explicit(&m->callbacks,memory_order_relaxed); }
uint64_t meterFrames(AudioMeter *m) { return atomic_load_explicit(&m->frames,memory_order_relaxed); }
uint64_t meterInvalidBuffers(AudioMeter *m) { return atomic_load_explicit(&m->invalid,memory_order_relaxed); }
float meterPeak(AudioMeter *m) { uint32_t bits=atomic_load_explicit(&m->peak,memory_order_relaxed);float peak;memcpy(&peak,&bits,sizeof(peak));return peak; }
void routeAudio(const AudioBufferList *input, AudioBufferList *output, uint32_t inputStart, AudioMeter *m) {
    atomic_fetch_add_explicit(&m->callbacks,1,memory_order_relaxed);
    for(uint32_t b=0;b<output->mNumberBuffers;b++) if(output->mBuffers[b].mData) memset(output->mBuffers[b].mData,0,output->mBuffers[b].mDataByteSize);
    const float *src[2]={0}; uint32_t stride[2]={0},capacity[2]={0}; unsigned channel=0;
    for(uint32_t b=inputStart;b<input->mNumberBuffers && channel<2;b++) {
        const AudioBuffer *p=&input->mBuffers[b];
        if(!p->mData || !p->mNumberChannels) continue;
        for(uint32_t c=0;c<p->mNumberChannels && channel<2;c++,channel++) {
            src[channel]=(const float*)p->mData+c;stride[channel]=p->mNumberChannels;capacity[channel]=p->mDataByteSize/(sizeof(float)*p->mNumberChannels);
        }
    }
    if(channel==0) { atomic_fetch_add_explicit(&m->invalid,1,memory_order_relaxed);return; }
    if(channel==1) {src[1]=src[0];stride[1]=stride[0];capacity[1]=capacity[0];}
    uint32_t n=capacity[0]<capacity[1]?capacity[0]:capacity[1],outChannels=0;
    for(uint32_t b=0;b<output->mNumberBuffers;b++) outChannels+=output->mBuffers[b].mNumberChannels;
    float peak=0; unsigned destChannel=0;uint32_t written=0;
    for(uint32_t b=0;b<output->mNumberBuffers && destChannel<2;b++) {
        AudioBuffer *p=&output->mBuffers[b];if(!p->mData || !p->mNumberChannels) {destChannel+=p->mNumberChannels;continue;}
        uint32_t outFrames=p->mDataByteSize/(sizeof(float)*p->mNumberChannels),frames=n<outFrames?n:outFrames;
        if(frames>written) written=frames;
        for(uint32_t c=0;c<p->mNumberChannels && destChannel<2;c++,destChannel++) {
            float *dest=(float*)p->mData+c;
            for(uint32_t f=0;f<frames;f++) { float sample=outChannels==1 ? (src[0][f*stride[0]]+src[1][f*stride[1]])*.5f : src[destChannel][f*stride[destChannel]];dest[f*p->mNumberChannels]=sample;if(fabsf(sample)>peak) peak=fabsf(sample); }
        }
    }
    uint32_t bits;memcpy(&bits,&peak,sizeof(bits));atomic_store_explicit(&m->peak,bits,memory_order_relaxed);
    atomic_fetch_add_explicit(&m->frames,written,memory_order_relaxed);
}

OSStatus routerCreateIOProc(AudioDeviceID device,uint32_t inputStart,AudioMeter *meter,AudioDeviceIOProcID *proc) {
    return AudioDeviceCreateIOProcIDWithBlock(proc,device,NULL, ^(const AudioTimeStamp *now,const AudioBufferList *input,const AudioTimeStamp *inputTime,AudioBufferList *output,const AudioTimeStamp *outputTime) { routeAudio(input,output,inputStart,meter); });
}

int routerProcessPath(int pid,char *buffer,uint32_t size) {return proc_pidpath(pid,buffer,size);}
