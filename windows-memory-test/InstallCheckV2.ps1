[CmdletBinding()]
param(
 [switch]$Quick,
 [ValidateLength(1,60)][string]$Label='未指定内存条',
 [switch]$SelfTest
)
$ErrorActionPreference='Stop'
$MemoryMB=if($Quick -or $SelfTest){16}else{1024}
$mode=if($SelfTest){'SELFTEST'}elseif($Quick){'Quick'}else{'Full'}
$tag="$mode-$(Get-Date -Format yyyyMMdd-HHmmss)-$([guid]::NewGuid().ToString('N').Substring(0,8))"
$log=Join-Path $PSScriptRoot "$tag.txt"
$dir=Join-Path ([IO.Path]::GetTempPath()) $tag
function Write-Record([string]$line){
 $entry="$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $line"
 Add-Content -LiteralPath $log -Value $entry -Encoding UTF8
 Write-Host $entry
}
$created=$false
$code=2
try {
 Write-Record "$mode  日志 $log"
 if($SelfTest){Write-Record '人为注错自检，不作为硬件检测结果'}
 $os=Get-CimInstance Win32_OperatingSystem
 Write-Record "标签 $Label  上次启动 $($os.LastBootUpTime.ToString('s'))  固定区 $MemoryMB MiB  PID $PID"
 foreach($m in Get-CimInstance Win32_PhysicalMemory){
  Write-Record "$($m.DeviceLocator) $($m.PartNumber) $($m.Capacity/1GB) GiB $($m.ConfiguredClockSpeed) MT/s $($m.ConfiguredVoltage) mV"
 }
 if(-not [Environment]::Is64BitProcess){throw '请使用 64 位 PowerShell'}
 if($os.FreePhysicalMemory/1024 -lt ($MemoryMB+2048)){throw '可用内存不足，请减小 MemoryMB 或关闭其他程序'}
 if([IO.DriveInfo]::new([IO.Path]::GetPathRoot($dir)).AvailableFreeSpace -lt 512MB){throw '临时盘可用空间不足 512 MiB'}
 $null=New-Item -ItemType Directory -Path $dir
 $created=$true
 $src=@"
using System;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Text;

public static class InstallProbeV2 {
 const int MB=1048576, Size=32*MB;
 [DllImport("kernel32.dll",SetLastError=true)]
 static extern IntPtr VirtualAlloc(IntPtr address,UIntPtr size,uint type,uint protect);
 [DllImport("kernel32.dll",SetLastError=true)]
 static extern bool VirtualFree(IntPtr address,UIntPtr size,uint type);
 [DllImport("kernel32.dll",SetLastError=true)]
 static extern bool GlobalMemoryStatusEx([In,Out] ulong[] status);
 public static int Headroom(){
   ulong[] info=new ulong[8];info[0]=64;
   if(!GlobalMemoryStatusEx(info))throw new System.ComponentModel.Win32Exception();
   return (int)(Math.Min(info[2],info[4])/MB);
 }
 static IntPtr area;
 static int length;
 static long[] buf=new long[MB/8];
 public static void Allocate(int size){
   if(area!=IntPtr.Zero||size<1||size>20480)throw new InvalidOperationException();
   if(Headroom()<size+3072)throw new Exception("Insufficient free memory or commit headroom");
   area=VirtualAlloc(IntPtr.Zero,new UIntPtr((ulong)size*MB),0x3000,4);
   if(area==IntPtr.Zero)throw new System.ComponentModel.Win32Exception();
   length=size;
 }
 public static void Free(){
   if(area!=IntPtr.Zero&&!VirtualFree(area,UIntPtr.Zero,0x8000))throw new System.ComponentModel.Win32Exception();
   area=IntPtr.Zero;length=0;
 }
 // Page-aligned read/write test. The 1 MiB scratch copy is part of the tested path.
 public static string Scan(int pattern,int seed,bool write,bool inject){
   if(area==IntPtr.Zero)throw new InvalidOperationException();
   differences=bits=hits47=0;details=new StringBuilder();
   long[] values={0L,-1L,unchecked((long)0xAAAAAAAAAAAAAAAAUL),0x5555555555555555L,0L};
   if(inject) Marshal.WriteByte(area,47,(byte)(Marshal.ReadByte(area,47)^64));
   for(int j=0;j<length;j++){
     if(j%256==0 && Headroom()<1536)throw new Exception("Low memory, test stopped");
     long off=(long)j*MB;
     IntPtr p=new IntPtr(area.ToInt64()+off);
     if(!write)Marshal.Copy(p,buf,0,buf.Length);
     ulong x=0x9E3779B97F4A7C15UL ^ ((ulong)seed<<32) ^ (uint)j;
     for(int i=0;i<buf.Length;i++){
       long v=values[pattern];
       if(pattern==4){x^=x<<13;x^=x>>7;x^=x<<17;v=unchecked((long)x);}
       if(write)buf[i]=v;
       else if(buf[i]!=v){
         for(int k=0;k<8;k++){
          byte a=(byte)(v>>(8*k)),b=(byte)(buf[i]>>(8*k));
          if(a!=b)Difference("RAM-page",off+i*8+k,a,b);
         }
       }
     }
     if(write)Marshal.Copy(buf,0,p,buf.Length);
     if(differences>0)break;
   }
   return Result();
 }
 static byte[][] ram;
 static byte[] package, cached, direct, raw, output, expected;
 static string archive, target;
 static long differences, bits, hits47;
 static StringBuilder details;

 // Recreate each byte from its logical position, without a second RAM reference copy.
 static void Pattern(byte[] b, uint seed, long start, bool fill, string stage) {
   unchecked {
    uint x=seed;
    for(int i=0;i<b.Length;i++){
     x^=x<<13; x^=x>>17; x^=x<<5;
     byte v=(byte)(x>>24);
     if(fill) b[i]=v;
     else if(b[i]!=v) Difference(stage,start+i,v,b[i]);
    }
   }
 }
 static void Difference(string stage,long pos,byte want,byte got){
   int xor=want^got;
   differences++;
   if(pos%64==47)hits47++;
   string list="";
   for(int k=0;k<8;k++)if((xor&(1<<k))!=0){bits++;if(differences<=32) list+=k+",";}
   if(differences<=32)details.AppendFormat("\n{0} offset={1} mod64={2} expected={3:X2} actual={4:X2} xor={5:X2} bit={6}",stage,pos,pos%64,want,got,xor,list.TrimEnd(','));
 }
 static void Compare(string stage,byte[] a,byte[] b){
   if(a.Length!=b.Length)throw new IOException(stage+" length mismatch");
   for(int i=0;i<a.Length;i++)if(a[i]!=b[i])Difference(stage,i,a[i],b[i]);
 }
 [DllImport("kernel32.dll",SetLastError=true,CharSet=CharSet.Unicode)]
 static extern SafeFileHandle CreateFileW(string p,uint a,uint s,IntPtr z,uint m,uint f,IntPtr t);
 [DllImport("kernel32.dll",SetLastError=true)]
 static extern bool ReadFile(SafeFileHandle h,IntPtr p,uint l,out uint n,IntPtr o);
 static void ReadDirect(string path,byte[] b){
   using(var h=CreateFileW(path,0x80000000,1,IntPtr.Zero,3,0x20000000,IntPtr.Zero)){
    if(h.IsInvalid)throw new System.ComponentModel.Win32Exception();
    IntPtr mem=Marshal.AllocHGlobal(MB+65536);
    try{
     IntPtr aligned=new IntPtr((mem.ToInt64()+65535L)&~65535L);
     for(int i=0;i<b.Length;){
      uint n;
      if(!ReadFile(h,aligned,MB,out n,IntPtr.Zero))throw new System.ComponentModel.Win32Exception();
      if(n==0||n>b.Length-i)throw new IOException("Direct read length mismatch");
      Marshal.Copy(aligned,b,i,(int)n);i+=(int)n;
     }
    }finally{Marshal.FreeHGlobal(mem);}
   }
 }
 static void ReadFully(Stream s,byte[] b){
   for(int i=0;i<b.Length;){
     int n=s.Read(b,i,b.Length-i);
     if(n==0)throw new EndOfStreamException();
     i+=n;
   }
   if(s.ReadByte()!=-1)throw new IOException("Unexpected trailing data");
 }
 static void WriteFile(string path,byte[] b,FileMode mode){
   using(var s=new FileStream(path,mode,FileAccess.Write,FileShare.None)){s.Write(b,0,b.Length);s.Flush(true);}
 }
 public static void Init(string folder,int count){
   archive=Path.Combine(folder,"sample.gz");target=Path.Combine(folder,"payload.bin");
   ram=new byte[count][];
   for(int j=0;j<count;j++){ram[j]=new byte[MB];Pattern(ram[j],(uint)j+1,0,true,"");}
   raw=new byte[Size];output=new byte[Size];expected=new byte[Size];
   Pattern(expected,0x71234567,0,true,"");
   using(var stream=new MemoryStream()){
    using(var gz=new GZipStream(stream,CompressionLevel.Fastest,true))gz.Write(expected,0,Size);
    package=stream.ToArray();
   }
   cached=new byte[package.Length];direct=new byte[package.Length];
   WriteFile(archive,package,FileMode.CreateNew);
 }
 public static string Run(int round,bool inject){
   differences=bits=hits47=0;details=new StringBuilder();
   if(inject)ram[1][47]^=0x40;
   for(int j=0;j<ram.Length;j++)Pattern(ram[j],(uint)j+1,(long)j*MB,false,"RAM");
   if(differences!=0)return Result();
   using(var s=File.OpenRead(archive))ReadFully(s,cached);
   ReadDirect(archive,direct);
   Compare("GZIP-reference-vs-cache",package,cached);
   Compare("GZIP-reference-vs-direct",package,direct);
   Compare("GZIP-direct-vs-cache",direct,cached);
   if(differences!=0)return Result();
   using(var gz=new GZipStream(new MemoryStream(cached),CompressionMode.Decompress))ReadFully(gz,raw);
   Pattern(raw,0x71234567,0,false,"Unpacked");
   if(differences!=0)return Result();
   WriteFile(target,raw,round==1?FileMode.CreateNew:FileMode.Truncate);
   using(var s=File.OpenRead(target))ReadFully(s,output);
   ReadDirect(target,expected);
   Pattern(output,0x71234567,0,false,"Installed-cache");
   Pattern(expected,0x71234567,0,false,"Installed-direct");
   Compare("Installed-direct-vs-cache",expected,output);
   return Result();
 }
 static string Result(){
   if(differences==0)return "PASS";
   return String.Format("MISMATCH comparison_bytes={0} comparison_bits={1} mod64_47={2} (first 32 shown)",differences,bits,hits47)+details.ToString();
 }
 public static void Release(){Free();ram=null;package=cached=direct=raw=output=expected=null;}
}
"@
 if(-not ('InstallProbeV2' -as [type])){if($PSVersionTable.PSVersion.Major -lt 6){$opts=New-Object System.CodeDom.Compiler.CompilerParameters; $opts.CompilerOptions='/optimize'; $opts.GenerateInMemory=$true; $null=$opts.ReferencedAssemblies.Add('System.dll'); Add-Type -TypeDefinition $src -CompilerParameters $opts}else{Add-Type -TypeDefinition $src -CompilerOptions '/optimize'}}
 Write-Record "生成 32 MiB 模拟安装包，临时目录 $dir"
 [InstallProbeV2]::Init($dir,$MemoryMB)
 $patterns=@('00','FF','AA','55','Random')
 function Confirm-Result([string]$value){
  if($value -ne 'PASS'){Write-Record $value;throw 'DATA_MISMATCH'}
 }
 if($SelfTest){
  [InstallProbeV2]::Allocate(16)
  foreach($k in 0..4){
   Confirm-Result ([InstallProbeV2]::Scan($k,1,$true,$false))
   $r=[InstallProbeV2]::Scan($k,1,$false,$true)
   if($r -notmatch 'comparison_bytes=1 comparison_bits=1 mod64_47=1 ' -or $r -notmatch 'RAM-page offset=47 mod64=47 .*xor=40 bit=6'){throw "自检失败 $r"}
   Write-Record "SELFTEST $($patterns[$k]) PASS 人为注错 offset=47 bit=6"
  }
  [InstallProbeV2]::Free()
  if([InstallProbeV2]::Run(1,$true) -notmatch 'RAM offset=1048623 mod64=47 .*xor=40 bit=6'){throw '固定区自检失败'}
  Write-Record 'SELFTEST PASS 固定区与五种图样均识别出注入错误'
 }else{
  $size=if($Quick){64}else{[int][Math]::Min(20480.0,256*[math]::Floor(([InstallProbeV2]::Headroom()-4096)/256))}
  if($size -lt 64){throw '剩余内存不足'}
  $cycles=if($Quick){1}else{2}
  $total=10*$cycles
  $n=0
  Write-Record "固定区 $MemoryMB MiB 全程保留，大容量区 $size MiB，按可用内存和提交余量调整。共 $total 轮。"
  $timer=[Diagnostics.Stopwatch]::StartNew()
  foreach($cycle in 1..$cycles){
   foreach($stage in '大容量','动态'){
    $dynamic=$stage -eq '动态'
    try {
     if(!$dynamic){[InstallProbeV2]::Allocate($size)}
     foreach($k in 4,0,1,2,3){
      $n++
      $mb=$size
      if($dynamic){
       $mb=if($Quick){32+$k}else{2048+256*$k}
       [InstallProbeV2]::Allocate($mb)
      }
      $wait=if($Quick){0}elseif($dynamic){30}else{90}
      Write-Record "[$n/$total] $stage $mb MiB  图样 $($patterns[$k])  种子 $n  写入中"
      Confirm-Result ([InstallProbeV2]::Scan($k,$n,$true,$false))
      Write-Record "[$n/$total] 保留 $wait 秒，同时校验固定区并模拟安装"
      Confirm-Result ([InstallProbeV2]::Run($n,$false))
      if($wait){Start-Sleep -Seconds $wait}
      Write-Record "[$n/$total] 正在逐字节校验 $stage 区"
      Confirm-Result ([InstallProbeV2]::Scan($k,$n,$false,$false))
      if($dynamic){[InstallProbeV2]::Free()}
      Write-Record "[$n/$total] PASS   累计 $([int]$timer.Elapsed.TotalSeconds) 秒"
     }
    }finally{[InstallProbeV2]::Free()}
   }
  }
  Confirm-Result ([InstallProbeV2]::Run(($n+1),$false))
  Write-Record "全部完成 PASS  $n/$total 轮及最终复查通过。仅表示测试范围内未发现差异。"
 }
 $code=0
} catch {
 if($_.Exception.Message -eq 'DATA_MISMATCH'){$code=1;Write-Record 'MISMATCH 检测到数据差异，已停止。请保留日志。'}
 else{$code=2;Write-Record "ERROR 测试未完成 $($_.Exception.GetBaseException().Message)"}
}
finally {
 if('InstallProbeV2' -as [type]){[InstallProbeV2]::Release()}
 if($created){
  try {
   foreach($name in 'sample.gz','payload.bin'){[IO.File]::Delete((Join-Path $dir $name))}
   [IO.Directory]::Delete($dir,$false)
  }catch{Write-Warning "请检查临时目录 $dir"}
 }
}
exit $code



