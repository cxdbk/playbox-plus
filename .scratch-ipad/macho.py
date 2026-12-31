import struct,os,glob,sys
LC={0x1:'SEGMENT',0x2:'SYMTAB',0xc:'LOAD_DYLIB',0xe:'ID_DYLIB',0x80000018:'LOAD_WEAK',0x18:'LOAD_WEAK2',0x80000018:'LOAD_WEAK',0x1c:'RPATH',0x1d:'CODE_SIGNATURE',0x21:'ENCRYPTION',0x24:'VERSION_MIN_IPHONEOS',0x32:'BUILD_VERSION',0x8000001f:'REEXPORT',0x80000028:'MAIN',0x26:'FUNCTION_STARTS',0x29:'DYLD_INFO_ONLY',0x80000022:'DYLD_INFO',0x8000001c:'RPATH2'}
def parse(path):
 data=open(path,'rb').read()
 offs=[]
 magic=struct.unpack_from('>I',data,0)[0]
 if magic in (0xcafebabe,0xcafebabf):
  n=struct.unpack_from('>I',data,4)[0]
  for i in range(n):
   if magic==0xcafebabe:
    cpu,sub,off,size,align=struct.unpack_from('>IIIII',data,8+i*20)
   else:
    cpu,sub,off,size,align,res=struct.unpack_from('>IIQQII',data,8+i*32)
   offs.append((cpu,off,size))
 else: offs=[(None,0,len(data))]
 for cpu,off,size in offs:
  magic,ct,cs,ft,ncmd,sizeofcmds,flags,res=struct.unpack_from('<IIIIIIII',data,off)
  print(f"\n{path} arch cpu={cpu} filetype={ft} ncmd={ncmd} flags={flags:x}")
  p=off+32
  for i in range(ncmd):
   cmd,cmdsize=struct.unpack_from('<II',data,p)
   name=LC.get(cmd,hex(cmd))
   if cmd in (0xc,0xe,0x80000018,0x18,0x8000001f,0xd,0x80000023):
    noff=struct.unpack_from('<I',data,p+8)[0]
    s=data[p+noff:p+cmdsize].split(b'\0')[0].decode(errors='replace')
    print(' ',name,s)
   elif cmd==0x32:
    plat,minos,sdk,ntools=struct.unpack_from('<IIII',data,p+8)
    def v(x): return f"{x>>16}.{(x>>8)&255}.{x&255}"
    print('  BUILD_VERSION platform',plat,'minos',v(minos),'sdk',v(sdk))
   elif cmd==0x24:
    ver,sdk=struct.unpack_from('<II',data,p+8)
    def v(x): return f"{x>>16}.{(x>>8)&255}.{x&255}"
    print('  VERSION_MIN',v(ver),v(sdk))
   elif cmd in (0x1c,0x8000001c):
    noff=struct.unpack_from('<I',data,p+8)[0]
    print('  RPATH',data[p+noff:p+cmdsize].split(b'\0')[0])
   elif cmd==0x1d:
    doff,dsize=struct.unpack_from('<II',data,p+8); print('  CODE_SIGNATURE off',doff,'size',dsize)
   elif cmd==0x21:
    coff,csize,cid=struct.unpack_from('<III',data,p+8); print('  ENCRYPTION',coff,csize,cid)
   p+=cmdsize
for a in sys.argv[1:]:
 for f in sorted(glob.glob(a)): parse(f)
