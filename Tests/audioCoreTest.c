#include "audioCore.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static AudioBufferList *list(unsigned count) { AudioBufferList *p=calloc(1,offsetof(AudioBufferList,mBuffers)+count*sizeof(AudioBuffer)); p->mNumberBuffers=count; return p; }
int main(void) {
    AudioMeter *m=meterCreate();
    float in[]={0.25f,-0.5f,0.75f,0.125f}; float out[6]={9,9,9,9,9,9};
    AudioBufferList *i=list(1),*o=list(1);
    i->mBuffers[0]=(AudioBuffer){2,sizeof(in),in}; o->mBuffers[0]=(AudioBuffer){2,sizeof(out),out};
    routeAudio(i,o,0,m); assert(memcmp(in,out,sizeof(in))==0); assert(out[4]==0 && out[5]==0);
    assert(meterFrames(m)==2); assert(fabsf(meterPeak(m)-0.75f)<0.00001f);
    free(i);free(o);
    float left[]={.2f,.4f},right[]={-.2f,-.4f},hardware[]={9,9},mono[]={9,9};
    i=list(3);o=list(1); i->mBuffers[0]=(AudioBuffer){1,sizeof(hardware),hardware}; i->mBuffers[1]=(AudioBuffer){1,sizeof(left),left};i->mBuffers[2]=(AudioBuffer){1,sizeof(right),right}; o->mBuffers[0]=(AudioBuffer){1,sizeof(mono),mono};
    routeAudio(i,o,1,m);assert(mono[0]==0 && mono[1]==0);free(i);free(o);
    float splitL[2],splitR[2];i=list(1);o=list(2);i->mBuffers[0]=(AudioBuffer){2,sizeof(in),in};o->mBuffers[0]=(AudioBuffer){1,sizeof(splitL),splitL};o->mBuffers[1]=(AudioBuffer){1,sizeof(splitR),splitR};
    routeAudio(i,o,0,m);assert(splitL[0]==.25f && splitL[1]==.75f);assert(splitR[0]==-.5f && splitR[1]==.125f);
    i->mBuffers[0].mData=NULL;routeAudio(i,o,0,m);assert(splitL[0]==0 && splitR[0]==0); assert(meterInvalidBuffers(m)>0);
    free(i);free(o);meterDestroy(m);puts("PASS: unchanged stereo samples, zero tail, planar/mono mapping, hardware-input exclusion, invalid-buffer silence");
}
