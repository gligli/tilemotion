// Adapted from https://github.com/nicodv/kmodes

unit kmodes;

//{$define GENERIC_DISSIM}

{$mode objfpc}{$H+}

interface

uses
  Classes, SysUtils, Types, Math, LazLogger, mtpool, windows, extern;

const
  cKModesFeatureCount = 64;
  cPhi = (1 + sqrt(5)) / 2;
  cInvPhi = 1 / cPhi;

type
  PInteger = ^Integer;
  TCompareFunction=function(Item1,Item2,UserParameter:Pointer):Integer;
  TIntegerDynArray2 = array of TIntegerDynArray;
  TIntegerDynArray3 = array of TIntegerDynArray2;
  TByteDynArray2 = array of TByteDynArray;
  TByteDynArray3 = array of TByteDynArray2;
  TUInt64DynArray = array of UInt64;
  TUInt64DynArray2 = array of TUInt64DynArray;
  TUInt64DynArray3 = array of TUInt64DynArray2;

  TKmodesRun = packed record
    Labels: TIntegerDynArray;
    Centroids: TByteDynArray2;
    Cost: UInt64;
    NIter: Integer;
    TotalMoves: Integer;
    StartingPoint: Integer;
  end;

  { TKModes }

  TKModes = class
  private
    membship: TIntegerDynArray;
    X: TByteDynArray2;
    Weights: TCardinalDynArray;
    centroids: TByteDynArray2;
    cl_attr_freq: TUInt64DynArray3;
    MaxIter, NumClusters, NumThreads, NumAttrs, NumPoints: Integer;
    Log: Integer;
    LogLabel: String;
    FMTPool: TMTPool;

    function CountClusterMembers(cluster: Integer): UInt64;
    function GetMaxClusterMembers(out member_count: Integer): Integer;
    function KModesIter(var Seed: Cardinal; out Cost: UInt64): Integer;
    function InitFarthestFirst(InitPoint: Integer): TByteDynArray2;  // negative init_point means randomly chosen
    procedure MovePointCat(const point: TByteDynArray; ipoint, to_clust, from_clust: Integer);
  public
    constructor Create(aNumThreads: Integer = 0; aMaxIter: Integer = -1; aLog: Integer = 1; aLogLabel: String = '');
    destructor Destroy; override;
    function ComputeKModes(const ADataset: TByteDynArray2; const AWeights: TCardinalDynArray; ANumClusters, ANumInit, ANumModalities: Integer; out FinalLabels: TIntegerDynArray; out FinalCentroids: TByteDynArray2): Integer;
    // negative n_init means use -n_init as starting point
    // FinalLabels cluster indexes start at 1
  end;


function RandInt(Range: Cardinal; var Seed: Cardinal): Cardinal;
procedure QuickSort(var AData;AFirstItem,ALastItem,AItemSize:Integer;ACompareFunction:TCompareFunction;AUserParameter:Pointer=nil);
function MatchingDissim(const a: TByteDynArray; const b: TByteDynArray): UInt64; inline; overload;
function MatchingDissim(a: PBYTE; b: PByte; count: Integer): UInt64; inline; overload;
function GetMinMatchingDissim(const a: TByteDynArray2; const b: TByteDynArray; out bestDissim: UInt64): Integer; overload;

implementation

{$PUSH}
{$RANGECHECKS OFF}
function RandInt(Range: Cardinal; var Seed: Cardinal): Cardinal;
begin
  Seed := Integer(Seed * $08088405) + 1;
  Result := (Seed * Range) shr 32;
end;
{$POP}

procedure QuickSort(var AData;AFirstItem,ALastItem,AItemSize:Integer;ACompareFunction:TCompareFunction;AUserParameter:Pointer=nil);
var I, J, P: Integer;
    PData,P1,P2: PByte;
    Tmp: array[0..255] of Byte;
begin
  if ALastItem <= AFirstItem then
    Exit;

  Assert(AItemSize < SizeOf(Tmp),'AItemSize too big!');
  PData:=PByte(@AData);
  repeat
    I := AFirstItem;
    J := ALastItem;
    P := (AFirstItem + ALastItem) shr 1;
    repeat
      P1:=PData;Inc(P1,I*AItemSize);
      P2:=PData;Inc(P2,P*AItemSize);
      while ACompareFunction(P1, P2, AUserParameter) < 0 do
      begin
        Inc(I);
        Inc(P1,AItemSize);
      end;
      P1:=PData;Inc(P1,J*AItemSize);
      //P2:=PData;Inc(P2,P*AItemSize); already done
      while ACompareFunction(P1, P2, AUserParameter) > 0 do
      begin
        Dec(J);
        Dec(P1,AItemSize);
      end;
      if I <= J then
      begin
        P1:=PData;Inc(P1,I*AItemSize);
        P2:=PData;Inc(P2,J*AItemSize);
        Move(P2^, Tmp[0], AItemSize);
        Move(P1^, P2^, AItemSize);
        Move(Tmp[0], P1^, AItemSize);

        if P = I then
          P := J
        else if P = J then
          P := I;
        Inc(I);
        Dec(J);
      end;
    until I > J;
    if AFirstItem < J then QuickSort(AData,AFirstItem,J,AItemSize,ACompareFunction,AUserParameter);
    AFirstItem := I;
  until I >= ALastItem;
end;

function CompareLines(Item1,Item2,UserParameter:Pointer): Integer;
begin
  Result := CompareByte(PByteArray(Item1)^[0], PByteArray(Item2)^[0], SizeInt(UserParameter));
end;

function CompareDis(Item1,Item2,UserParameter:Pointer): Integer;
begin
  Result := CompareValue(PByte(UserParameter)[PInteger(Item1)^], PByte(UserParameter)[PInteger(Item2)^]);
end;

function GetMaxValueIndex(const arr: TUInt64DynArray): Integer; overload;
var
  ik: Integer;
  best: UInt64;
begin
  Result := -1;
  best := 0;
  for ik := 0 to High(arr) do
    if arr[ik] > best then
    begin
      best := arr[ik];
      Result := ik;
    end;
end;

function MatchingDissim(const a: TByteDynArray; const b: TByteDynArray): UInt64; inline; overload;
begin
  Result := MatchingDissim(@a[0], @b[0], Length(a));
end;

function MatchingDissim(a: PByte; b: PByte; count: Integer): UInt64; inline; overload;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to count - 1 do
  begin
    if a[i] <> b[i] then
      Result += 1;
  end;
end;

{$if defined(GENERIC_DISSIM) or not defined(CPUX86_64)}

function GetMinMatchingDissim(const a: TByteDynArray2; const b: TByteDynArray; out bestDissim: UInt64): Integer; overload;
var
  i: Integer;
  dis, best: UInt64;
begin
  Result := -1;
  best := High(UInt64);
  for i := 0 to High(a) do
  begin
    dis := MatchingDissim(a[i], b);
    if dis <= best then
    begin
      best := dis;
      Result := i;
    end;
  end;

  bestDissim := best;
end;

function GetMinMatchingDissim(a: PPByte; b: PByte; rowCount, colCount: Integer; out bestDissim: UInt64): Integer; overload;
var
  i: Integer;
  dis, best: UInt64;
begin
  Result := -1;
  best := High(UInt64);
  for i := 0 to rowCount - 1 do
  begin
    dis := MatchingDissim(a[i], b, colCount);
    if dis <= best then
    begin
      best := dis;
      Result := i;
    end;
  end;

  bestDissim := best;
end;

{$else}

function GetMinMatchingDissim_Asm(item_rcx: PByte; list_rdx: PPByte; count_r8: UInt64; pbest_r9: PUInt64): Int64; register; assembler; nostackframe;
label loop, worst;
asm
  push rbx
  push rcx
  push rsi
  push rdi
  push r8
  push r10
  push rdx

  sub rsp, 16 * 8
  movdqu oword ptr [rsp],       xmm0
  movdqu oword ptr [rsp + $10], xmm1
  movdqu oword ptr [rsp + $20], xmm2
  movdqu oword ptr [rsp + $30], xmm3
  movdqu oword ptr [rsp + $40], xmm6
  movdqu oword ptr [rsp + $50], xmm7
  movdqu oword ptr [rsp + $60], xmm8
  movdqu oword ptr [rsp + $70], xmm9

  movdqu xmm6, oword ptr [rcx]
  movdqu xmm7, oword ptr [rcx + $10]
  movdqu xmm8, oword ptr [rcx + $20]
  movdqu xmm9, oword ptr [rcx + $30]

  lea rbx, [rdx + 8 * r8]

  lea rax, [rdx - 8]

  xor rdi, rdi

  xor r8, r8
  dec r8

  loop:
    mov rcx, qword ptr [rdx]

    movdqu xmm0, oword ptr [rcx]
    movdqu xmm1, oword ptr [rcx + $10]
    movdqu xmm2, oword ptr [rcx + $20]
    movdqu xmm3, oword ptr [rcx + $30]

    pcmpeqb xmm0, xmm6
    pcmpeqb xmm1, xmm7
    pcmpeqb xmm2, xmm8
    pcmpeqb xmm3, xmm9

    pmovmskb edi, xmm0
    mov rsi, rdi
    pmovmskb edi, xmm1
    rol rsi, 16
    or rsi, rdi
    pmovmskb edi, xmm2
    rol rsi, 16
    or rsi, rdi
    pmovmskb edi, xmm3
    rol rsi, 16
    or rsi, rdi

    not rsi
    popcnt rsi, rsi

    cmp rsi, r8
    ja worst

      mov r8, rsi
      mov rax, rdx

    worst:

    add rdx, 8
    cmp rdx, rbx
    jne loop

  movdqu xmm0, oword ptr [rsp]
  movdqu xmm1, oword ptr [rsp + $10]
  movdqu xmm2, oword ptr [rsp + $20]
  movdqu xmm3, oword ptr [rsp + $30]
  movdqu xmm6, oword ptr [rsp + $40]
  movdqu xmm7, oword ptr [rsp + $50]
  movdqu xmm8, oword ptr [rsp + $60]
  movdqu xmm9, oword ptr [rsp + $70]
  add rsp, 16 * 8

  mov qword ptr [r9], r8

  pop rdx

  sub rax, rdx
  sar rax, 3

  pop r10
  pop r8
  pop rdi
  pop rsi
  pop rcx
  pop rbx
end;

procedure UpdateMinDistance_Asm(item_rcx: PByte; list_rdx: PPByte; used_r8: PBoolean; mindist_r9: PUInt64; count: Integer); register; assembler;
label loop, used, start, done;
asm
  push rbx
  push rcx
  push rsi
  push rdi
  push rdx
  push r8
  push r9
  push r10

  sub rsp, 16 * 8
  movdqu oword ptr [rsp],       xmm0
  movdqu oword ptr [rsp + $10], xmm1
  movdqu oword ptr [rsp + $20], xmm2
  movdqu oword ptr [rsp + $30], xmm3
  movdqu oword ptr [rsp + $40], xmm6
  movdqu oword ptr [rsp + $50], xmm7
  movdqu oword ptr [rsp + $60], xmm8
  movdqu oword ptr [rsp + $70], xmm9

  movdqu xmm6, oword ptr [rcx]
  movdqu xmm7, oword ptr [rcx + $10]
  movdqu xmm8, oword ptr [rcx + $20]
  movdqu xmm9, oword ptr [rcx + $30]

  mov eax, count
  lea rbx, [rdx + 8 * rax]

  xor rdi, rdi

  xor eax, eax

  jmp start

  loop:
    mov rcx, qword ptr [rdx]

    movdqu xmm0, oword ptr [rcx]
    movdqu xmm1, oword ptr [rcx + $10]
    movdqu xmm2, oword ptr [rcx + $20]
    movdqu xmm3, oword ptr [rcx + $30]

    pcmpeqb xmm0, xmm6
    pcmpeqb xmm1, xmm7
    pcmpeqb xmm2, xmm8
    pcmpeqb xmm3, xmm9

    pmovmskb edi, xmm0
    mov rsi, rdi
    pmovmskb edi, xmm1
    rol rsi, 16
    or rsi, rdi
    pmovmskb edi, xmm2
    rol rsi, 16
    or rsi, rdi
    pmovmskb edi, xmm3
    rol rsi, 16
    or rsi, rdi

    not rsi
    popcnt rsi, rsi

    mov rax, qword ptr [r9]
    cmp rsi, rax
    cmovb rax, rsi
    mov qword ptr [r9], rax

    used:

    add rdx, 8
    inc r8
    add r9, 8

    start:

    cmp rdx, rbx
    je done

    cmp byte ptr [r8], 0
    jne used

    jmp loop

done:

  movdqu xmm0, oword ptr [rsp]
  movdqu xmm1, oword ptr [rsp + $10]
  movdqu xmm2, oword ptr [rsp + $20]
  movdqu xmm3, oword ptr [rsp + $30]
  movdqu xmm6, oword ptr [rsp + $40]
  movdqu xmm7, oword ptr [rsp + $50]
  movdqu xmm8, oword ptr [rsp + $60]
  movdqu xmm9, oword ptr [rsp + $70]
  add rsp, 16 * 8

  pop r10
  pop r9
  pop r8
  pop rdx
  pop rdi
  pop rsi
  pop rcx
  pop rbx

end;

function GetMinMatchingDissim(const a: TByteDynArray2; const b: TByteDynArray; out bestDissim: UInt64): Integer; overload;
var
  bd: UInt64;
begin
  Result := GetMinMatchingDissim_Asm(@b[0], PPByte(@a[0]), Length(a), @bd);
  bestDissim := bd;
end;

{$endif}

function TKModes.CountClusterMembers(cluster: Integer): UInt64;
var
  i: Integer;
  pm: PInteger;
begin
  Result := 0;
  pm := @membship[0];

  for i := 0 to High(membship) do
  begin
    if pm^ = cluster then
      Inc(Result, Weights[i]);
    Inc(pm);
  end;
end;

function TKModes.GetMaxClusterMembers(out member_count: Integer): Integer;
var
  mc_loc, mc, cluster, i: Integer;
  pm: PInteger;
begin
  Result := 0;
  mc := 0;

  for cluster := 0 to NumClusters - 1 do
  begin
    mc_loc := 0;
    pm := @membship[0];
    for i := 0 to High(membship) do
    begin
      if pm^ = cluster then
        Inc(mc_loc, Weights[i]);
      Inc(pm);
    end;

    if mc_loc >= mc then
    begin
      mc := mc_loc;
      Result := cluster;
    end;
  end;

  member_count := mc;
end;

function TKModes.InitFarthestFirst(InitPoint: Integer): TByteDynArray2;
{$if not(defined(GENERIC_DISSIM) or not defined(CPUX86_64))}
  type
    TUMD = record
      NumBins, NumPoints, BinSize, icenter: Integer;
      mindistance: TUInt64DynArray;
      used: TBooleanDynArray;
      X: TByteDynArray2;
    end;
    PUMD = ^TUMD;

  procedure DoUMD(AIndex: PtrInt; AData: Pointer);
  var
    UMD: PUMD;
    idx, cnt: Integer;
  begin
    UMD := PUMD(AData);

    cnt := UMD^.BinSize;
    idx := AIndex * cnt;
    if idx >= UMD^.NumBins - 1 then
      cnt :=  UMD^.NumPoints - idx;

    UpdateMinDistance_Asm(@UMD^.X[UMD^.icenter, 0], PPByte(@UMD^.X[idx]), @UMD^.used[idx], @UMD^.mindistance[idx], cnt);
  end;
{$endif}

var
  icentroid, ifarthest, i: Integer;
  max: UInt64;
  used: TBooleanDynArray;
  mindistance: TUInt64DynArray;

  procedure UpdateMinDistance(icenter: Integer); inline;
{$if defined(GENERIC_DISSIM) or not defined(CPUX86_64)}
  var
    i: Integer;
    dis: UInt64;
  begin
    for i := 0 to NumPoints - 1 do
      if not used[i] then
      begin
        dis := MatchingDissim(X[icenter], X[i]);
        if dis < mindistance[i] then
          mindistance[i] := dis;
      end;
  end;
{$else}
  const
    cBinSize = 262144;
  var
    UMD: TUMD;
  begin
    if (NumThreads <= 1) or (NumPoints <= cBinSize) then
    begin
      UpdateMinDistance_Asm(@X[icenter, 0], PPByte(@X[0]), @used[0], @mindistance[0], NumPoints);
    end
    else
    begin
      UMD.NumBins := (NumPoints - 1) div cBinSize + 1;
      UMD.NumPoints := NumPoints;
      UMD.BinSize := min(NumPoints, cBinSize);
      UMD.icenter := icenter;
      UMD.mindistance := mindistance;
      UMD.used := used;
      UMD.X := X;
      FMTPool.DoLocalProc(@DoUMD, 0, UMD.NumBins - 1, @UMD);
    end;
  end;
{$endif}

begin
  SetLength(Result, NumClusters, NumAttrs);
  SetLength(used, NumPoints);
  SetLength(mindistance, NumPoints);

  for icentroid := 0 to NumClusters - 1 do
    FillByte(Result[icentroid, 0], NumAttrs, High(Byte));
  FillChar(used[0], NumPoints, False);
  FillQWord(mindistance[0], NumPoints, High(UInt64));

  icentroid := 0;
  ifarthest := InitPoint;
  Move(X[ifarthest, 0], Result[icentroid, 0], NumAttrs);
  used[ifarthest] := True;
  UpdateMinDistance(ifarthest);

  for icentroid := 1 to NumClusters - 1 do
  begin
    max := 0;
    ifarthest := InitPoint;
    for i := 0 to NumPoints - 1 do
      if (MinDistance[i] >= max) and not Used[i] then
      begin
        max := MinDistance[i];
        ifarthest := i;
      end;

    Move(X[ifarthest, 0], Result[icentroid, 0], NumAttrs);
    used[ifarthest] := True;
    UpdateMinDistance(ifarthest);
  end;
end;

procedure TKModes.MovePointCat(const point: TByteDynArray; ipoint, to_clust, from_clust: Integer);
var
  iattr, curattr, current_centroid_value, old_centroid_value: Integer;
  current_centroid_freq, current_attribute_value_freq, w: UInt64;
  to_attr_counts, from_attr_counts: TUInt64DynArray;
begin
  w := Weights[ipoint];
  membship[ipoint] := to_clust;

  for iattr := 0 to High(point) do
  begin
    curattr := point[iattr];

    to_attr_counts := cl_attr_freq[to_clust, iattr];
    from_attr_counts := cl_attr_freq[from_clust, iattr];

    Inc(to_attr_counts[curattr], w);

    current_attribute_value_freq := to_attr_counts[curattr];
    current_centroid_value := centroids[to_clust, iattr];
    current_centroid_freq := to_attr_counts[current_centroid_value];
    if current_centroid_freq < current_attribute_value_freq then
      centroids[to_clust, iattr] := curattr;

    Dec(from_attr_counts[curattr], w);

    old_centroid_value := centroids[from_clust, iattr];
    if old_centroid_value = curattr then
      centroids[from_clust, iattr] := GetMaxValueIndex(from_attr_counts);
  end;
end;

constructor TKModes.Create(aNumThreads: Integer; aMaxIter: Integer; aLog: Integer; aLogLabel: String);
begin
  inherited Create;

  Self.MaxIter := aMaxIter;
  Self.NumThreads := IfThen(aNumThreads <= 0, HalfNumberOfProcessors, aNumThreads);
  Self.Log := aLog;
  Self.LogLabel := aLogLabel;

  FMTPool := TMTPool.Create(Self.NumThreads);
end;

destructor TKModes.Destroy;
begin
  inherited Destroy;

  FMTPool.Free;
end;

function TKModes.KModesIter(var Seed: Cardinal; out Cost: UInt64): Integer;
var
  clust: TIntegerDynArray;
  dis: TUInt64DynArray;

  procedure DoGMMD(AIndex: PtrInt; AData: Pointer);
  begin
    clust[AIndex] := GetMinMatchingDissim(centroids, X[AIndex], dis[AIndex]);
  end;

const
  cBinSize = 960;
var
  ipoint, old_clust, from_clust, rindx, cnt, dummy, i, bin, last: Integer;
  w: Cardinal;
  cost_acc: UInt64;
  choices: TIntegerDynArray;
begin
  Result := 0;
  cost_acc := 0;

  SetLength(choices, NumPoints);
  SetLength(clust, NumPoints);
  SetLength(dis, NumPoints);

  for bin := 0 to ((NumPoints - 1) div cBinSize + 1) - 1 do
  begin
    last := min((bin + 1) * cBinSize, NumPoints) - 1;

    if NumThreads <= 1 then
    begin
      for ipoint := bin * cBinSize to last do
        clust[ipoint] := GetMinMatchingDissim(centroids, X[ipoint], dis[ipoint]);
    end
    else
    begin
      FMTPool.DoLocalProc(@DoGMMD, bin * cBinSize, last, nil);
    end;

    for ipoint := bin * cBinSize to last do
    begin
      w := Weights[ipoint];
      Inc(cost_acc, dis[ipoint] * w);

      if membship[ipoint] <> clust[ipoint] then
      begin
        Inc(Result);
        old_clust := membship[ipoint];

        MovePointCat(X[ipoint], ipoint, clust[ipoint], old_clust);

        if CountClusterMembers(old_clust) = 0 then
        begin
          from_clust := GetMaxClusterMembers(dummy);
          //writeln('zero', #9, from_clust, #9, dummy);

          cnt := 0;
          for i := 0 to High(membship) do
            if membship[i] = from_clust then
            begin
              choices[cnt] := i;
              Inc(cnt);
            end;

          rindx := choices[RandInt(cnt, Seed)];

          MovePointCat(X[rindx], rindx, old_clust, from_clust);
        end;
      end;
    end;
  end;

  Cost := cost_acc;
end;

function TKModes.ComputeKModes(const ADataset: TByteDynArray2; const AWeights: TCardinalDynArray; ANumClusters,
  ANumInit, ANumModalities: Integer; out FinalLabels: TIntegerDynArray; out FinalCentroids: TByteDynArray2): Integer;

  procedure DoGMMD(AIndex: PtrInt; AData: Pointer);
  var
    dis: UInt64;
  begin
    membship[AIndex] := GetMinMatchingDissim(centroids, X[AIndex], dis);
  end;

const
  CMaxWorseGraces = 3;
var
  init: TByteDynArray2;
  all: array of TKmodesRun;
var
  i, j, init_no, iattr, ipoint, ik, itr, bestitr, moves, totalmoves, worsecounter, m: Integer;
  summemb, w, best, dis: UInt64;
  converged: Boolean;
  prevcost, cost, bestcost: UInt64;
  InvGoldenRatio, GRAcc: Single;
  Seed: Cardinal;
  bestmembship: TIntegerDynArray;
  bestcentroids: TByteDynArray2;
begin
  Seed := $42381337;

  X := ADataset;

  NumPoints := Length(X);
  NumClusters := ANumClusters;

  NumAttrs := 0;
  if NumPoints > 0 then
    NumAttrs := Length(X[0]);

  if MaxIter < 0 then
    MaxIter := MaxInt;

  Weights := AWeights;
  if not Assigned(Weights) then
  begin
    SetLength(Weights, NumPoints);
    FillDWord(Weights[0], NumPoints, 1);
  end;
  Assert(Length(Weights) = Length(X), 'X / Weights length mismatch!');

  init := nil;

  if ANumInit <= 0 then
  begin
    SetLength(all, 1);
    all[0].StartingPoint := -ANumInit;
  end
  else
  begin
    SetLength(all, ANumInit);
    InvGoldenRatio := power(NumPoints, 1 / ANumInit);
    GRAcc := 1;
    for i := 0 to ANumInit - 1 do
    begin
      all[i].StartingPoint := Round(GRAcc) - 1;
      if (i > 0) and (all[i].StartingPoint <= all[i - 1].StartingPoint) then
        all[i].StartingPoint := Min(NumPoints - 1, all[i - 1].StartingPoint + 1);
      GRAcc := GRAcc * InvGoldenRatio;
    end;
  end;

  for init_no := 0 to High(all) do
  begin
    SetLength(membship, NumPoints);
    SetLength(cl_attr_freq, NumClusters, NumAttrs, ANumModalities);

    if init = nil then
      centroids := InitFarthestFirst(all[init_no].StartingPoint)
    else
      centroids := init;

    FillDWord(membship[0], NumPoints, DWORD(-1));
    for j := 0 to NumClusters - 1 do
      for i := 0 to NumAttrs - 1 do
        FillQWord(cl_attr_freq[j, i, 0], ANumModalities, 0);


    if NumThreads <= 1 then
    begin
      for ipoint := 0 to NumPoints - 1 do
        membship[ipoint] := GetMinMatchingDissim(centroids, X[ipoint], dis);
    end
    else
    begin
      FMTPool.DoLocalProc(@DoGMMD, 0, NumPoints - 1, nil);
    end;

    for ipoint := 0 to NumPoints - 1 do
    begin
      m := membship[ipoint];
      w := Weights[ipoint];
      for iattr := 0 to NumAttrs - 1 do
        Inc(cl_attr_freq[m, iattr, X[ipoint, iattr]], w);
    end;

    for ik := 0 to NumClusters - 1  do
    begin
      summemb := CountClusterMembers(ik);
      if summemb = 0 then
      begin
        for iattr := 0 to NumAttrs - 1 do
          centroids[ik, iattr] := X[RandInt(NumPoints, Seed), iattr]
      end
      else
      begin
         for iattr := 0 to NumAttrs - 1 do
           centroids[ik, iattr] := GetMaxValueIndex(cl_attr_freq[ik, iattr]);
      end;
    end;

    if Log > 0 then
      WriteLn(LogLabel, 'Init done');

    itr := 0;
    converged := False;
    prevcost := High(UInt64);
    worsecounter := 0;
    totalmoves := 0;
    bestitr := 0;
    bestcost := High(UInt64);
    bestmembship := nil;
    bestcentroids := nil;

    while (itr < MaxIter) and not converged do
    begin
      Inc(itr);

      moves := KModesIter(Seed, cost);

      converged := cost > prevcost;
      if converged and SameValue(cost, prevcost, Max(1, prevcost div 1000)) then
      begin
        Inc(worsecounter);
        if worsecounter < CMaxWorseGraces then
          converged := False;
      end;
      converged := converged or (moves = 0);

      if cost <= bestcost then
      begin
        bestitr := itr;
        bestcost := cost;
        bestmembship := Copy(membship);
        SetLength(bestcentroids, Length(centroids));
        for i := 0 to High(centroids) do
          bestcentroids[i] := Copy(centroids[i]);
      end;

      prevcost := cost;

      totalmoves += moves;

      if Log > 1 then
        WriteLn(LogLabel, 'Itr: ', itr:3, ' Moves: ', moves: 6, ' Cost: ', cost:16);
    end;

    if Log > 0 then
      WriteLn(LogLabel, 'Itr: ', itr:3, ' Finished!'#9'BestItr: ', bestitr:3, ' BestCost: ', bestcost:16);

    all[init_no].Labels := bestmembship;
    all[init_no].Centroids := bestcentroids;
    all[init_no].Cost := bestcost;
    all[init_no].NIter := bestitr;
    all[init_no].TotalMoves := totalmoves;
  end;

  j := 0;
  best := High(UInt64);
  for i := 0 to High(all) do
    if all[i].Cost < best then
    begin
      best := all[i].Cost;
      j := i;
    end;

  FinalLabels := all[j].Labels;
  FinalCentroids := all[j].Centroids;
  Result := all[j].NIter;
end;

end.

