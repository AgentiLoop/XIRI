# cmp.py aiff wav : resample the file to 48 kHz and find it in the recording
import sys,wave,struct,numpy as np
d=open(sys.argv[1],'rb').read(); i=12; rate=ch=0
while i<len(d)-8:
    k,n=d[i:i+4],struct.unpack('>I',d[i+4:i+8])[0]; b=d[i+8:i+8+n]
    if k==b'COMM':
        ch,fr,bits=struct.unpack('>HIH',b[:8]); e=struct.unpack('>H',b[8:10])[0]; m=struct.unpack('>Q',b[10:18])[0]; rate=m*2.0**(e-16383-63)
    if k==b'SSND': pcm=np.frombuffer(b[8:8+fr*ch*2],'>i2').astype(float).reshape(-1,ch)
    i+=8+n+(n&1)
w=wave.open(sys.argv[2]); a=np.frombuffer(w.readframes(w.getnframes()),'<i2').reshape(-1,2).astype(float)
n=int(len(pcm)*48000/rate); t=np.arange(n)*rate/48000
print('file',rate,ch,len(pcm),'peak',abs(pcm).max())
for c in range(2):
    r=np.interp(t,np.arange(len(pcm)),pcm[:,min(c,ch-1)]); L=1<<int(np.ceil(np.log2(len(a)+n)))
    x=np.fft.irfft(np.fft.rfft(a[:,c],L)*np.conj(np.fft.rfft(r,L)),L); s=int(np.argmax(x[:len(a)])); seg=a[s:s+n,c]; r=r[:len(seg)]
    g=(seg@r)/(r@r); err=seg-g*r
    print('channel',c,'at %.3fs correlation %.5f gain %.4f residual %.1f dB'%(s/48000,(seg@r)/np.sqrt((seg@seg)*(r@r)),g,20*np.log10(np.sqrt((err@err)/(r@r))/g+1e-12)))
