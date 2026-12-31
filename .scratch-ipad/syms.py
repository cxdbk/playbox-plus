import struct,sys
def slices(data):
 if data[:4]==bytes.fromhex('cafebabe'):
  n,=struct.unpack_from('>I',data,4); out=[]
  for i in range(n):
   cpu,sub,off,size,align=struct.unpack_from('>IIIII',data,8+i*20); out.append(off)
  return out
 return [0]
for path in sys.argv[1:]:
 data=open(path,'rb').read()
 for off0 in slices(data):
  magic,ct,cs,ft,ncmd,sizeofcmds,flags,res=struct.unpack_from('<IIIIIIII',data,off0)
  print(path,'ncmd',ncmd)
  p=off0+32; symtab=None; dysym=None; libs=[]
  for i in range(ncmd):
   cmd,size=struct.unpack_from('<II',data,p)
   print(hex(cmd),size)
   if cmd==0x2: symtab=struct.unpack_from('<IIII',data,p+8)
   if cmd==0xb: dysym=struct.unpack_from('<18I',data,p+8)
   if cmd in (0xc,0x80000018,0x18):
    noff,=struct.unpack_from('<I',data,p+8); libs.append(data[p+noff:p+size].split(b'\0')[0].decode())
   p+=size
  print('libs',len(libs))
  if symtab:
   symoff,nsyms,stroff,strsize=symtab
   undef=[]; weak=[]
   for i in range(nsyms):
    n_strx,n_type,n_sect,n_desc,n_value=struct.unpack_from('<IBBhQ',data,off0+symoff+i*16)
    if n_strx==0: continue
    end=data.find(b'\0',off0+stroff+n_strx); name=data[off0+stroff+n_strx:end].decode(errors='replace')
    if (n_type & 0x0e)==0 and (n_type & 1):
     libord=(n_desc>>8)&0xff
     rec=(name,libord,n_desc)
     (weak if n_desc & 0x40 else undef).append(rec)
   print('undef strong',len(undef),'weakref',len(weak))
   for name,libord,desc in undef:
    lib=libs[libord-1] if 1<=libord<=len(libs) else str(libord)
    print('STRONG',lib,name,hex(desc))
   for name,libord,desc in weak:
    lib=libs[libord-1] if 1<=libord<=len(libs) else str(libord)
    print('WEAK',lib,name,hex(desc))
