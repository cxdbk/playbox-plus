import struct,sys,glob,os
def slices(data):
 if data[:4]==bytes.fromhex('cafebabe'):
  n,=struct.unpack_from('>I',data,4); return [struct.unpack_from('>I',data,16+i*20)[0] for i in range(n)]
 return [0]
for path in sys.argv[1:]:
 data=open(path,'rb').read()
 for off0 in slices(data):
  ncmd,=struct.unpack_from('<I',data,off0+16); p=off0+32; cs=None
  for i in range(ncmd):
   cmd,size=struct.unpack_from('<II',data,p)
   if cmd==0x1d: cs=struct.unpack_from('<II',data,p+8)
   p+=size
  print('\n',os.path.basename(path),'cs',cs,'filesize',len(data))
  if not cs: continue
  doff,dsize=cs; base=off0+doff
  magic,length,count=struct.unpack_from('>III',data,base)
  print(' superblob',hex(magic),length,count)
  for i in range(count):
   typ,off=struct.unpack_from('>II',data,base+12+i*8)
   m,l=struct.unpack_from('>II',data,base+off)
   print('  blob type',typ,hex(m),'len',l)
   if typ in (5,7):
    print(data[base+off+8:base+off+l][:2000].decode(errors='replace'))
   if typ==0:
    # CodeDirectory
    vals=struct.unpack_from('>IIIIIIIII',data,base+off)
    print('   CD header', [hex(x) for x in vals])
    # ident offset at +20, team at +? version dependent
    ident_off,=struct.unpack_from('>I',data,base+off+20)
    print('   ident',data[base+off+ident_off:base+off+ident_off+100].split(b'\0')[0])
