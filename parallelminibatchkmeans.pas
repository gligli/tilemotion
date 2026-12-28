// from https://github.com/CippoX/apple-silicon-kmeans/blob/main/LMD-K-means-Clustering-Algorithm/kmeans/parallel-mini-batch-kmeans.cpp
// ported to freepascal using AI
// improved by GliGli

unit ParallelMiniBatchKMeans;

{$mode objfpc}{$H+}
{$CODEALIGN LOCALMIN=16}

interface

uses
  Classes, SysUtils, Math, Types, fgl, mtpool, utils;

type
  { TParallelMiniBatchKMeans }

  TParallelMiniBatchKMeans = class
  const
    CDCTVectorSize = cMDPaletteSize * sqr(cTileWidth);
  type
    TFloat = Double;
    TFloatVector = array of TFloat;
    TDCTFloatVector = array[0 .. CDCTVectorSize - 1] of TFloat;
    TDCTVector = array[0 .. CDCTVectorSize - 1] of SmallInt;
    TDCTVectorDynArray = array of TDCTVector;
  private
    FImages: TDCTVectorDynArray;
    FWeights: TCardinalDynArray;
    FNumberOfCentroids: Integer;
    FMiniBatchSize: Integer;
    FClusters: TIntegerDynArray;
    FVX: array of UInt64;
    FCentroids: TDCTVectorDynArray;
    FMiniBatch: TIntegerDynArray;
    FNumberOfThreads: Cardinal;
    FMTPool: TMTPool;
    FRngMB: TKRng;
    FVerbose: Boolean;
    FVerboseTag: String;
    function MinimumEuclideanDistance(const v1, v2: TDCTVector; minDist: Cardinal): Cardinal;
    function EuclideanDistance(const v1, v2: TDCTVector): Cardinal;
    function OptimizedCalculateCentroidFromIndexes(const vectorIndexes: TIntegerDynArray): TDCTFloatVector;
    function IndexOfClosestCentroid(const point: TDCTVector): Integer;
    function ReturnClusterElementsIndexes(const cluster: Integer): TIntegerDynArray;
    function ReturnMiniBatchClusterElementsIndexes(const cluster: Integer; var weightsSum: UInt64): TIntegerDynArray;
    function MeanClusteringError: Double;
    procedure SelectMiniBatch(k: Integer);
    procedure InitFarthestFirst;
    procedure AssignWholeDataset;
    procedure AssignmentStep;
    procedure UpdateStep;
  public
    constructor Create(const _images: TDCTVectorDynArray; var _weights: TCardinalDynArray;
      _numberOfCentroids, _miniBatchSize: Integer; _numberOfThreads: Cardinal; _verbose: Boolean; _verboseTag: String = '');
    destructor Destroy; override;
    procedure Run;

    class function CompareEuclideanDCTPtr_asm(pa_rcx, pb_rdx: PSmallInt): Cardinal; register; assembler; static;

    property MTPool: TMTPool read FMTPool;
    property Clusters: TIntegerDynArray read FClusters;
    property Centroids: TDCTVectorDynArray read FCentroids;
  end;

implementation

constructor TParallelMiniBatchKMeans.Create(const _images: TDCTVectorDynArray; var _weights: TCardinalDynArray;
  _numberOfCentroids, _miniBatchSize: Integer; _numberOfThreads: Cardinal; _verbose: Boolean; _verboseTag: String);
var
  i: Integer;
begin
  FImages := _images;
  FWeights := _weights;
  FNumberOfCentroids := _numberOfCentroids;
  FMiniBatchSize := _miniBatchSize;
  FNumberOfThreads := _numberOfThreads;
  FVerbose := _verbose;
  FVerboseTag := _verboseTag;

  SetLength(FClusters, Length(FImages));
  for i := 0 to High(FClusters) do
    FClusters[i] := Integer(-1);

  SetLength(FVX, FNumberOfCentroids);
  for i := 0 to High(FVX) do
    FVX[i] := 0;

  FMTPool := TMTPool.Create(_numberOfThreads);
  FRngMB.init();
end;

destructor TParallelMiniBatchKMeans.Destroy;
begin
  FMTPool.Free;

  inherited Destroy;
end;

function TParallelMiniBatchKMeans.MinimumEuclideanDistance(const v1, v2: TDCTVector; minDist: Cardinal): Cardinal;
begin
  Result := minDist;
  if QuickTestEuclideanDCTPtr_asm(@v1[0], @v2[0], minDist) then
    Result := CompareEuclideanDCTPtr_asm(@v1[0], @v2[0]);
end;

function TParallelMiniBatchKMeans.EuclideanDistance(const v1, v2: TDCTVector): Cardinal;
begin
  Result := CompareEuclideanDCTPtr_asm(@v1[0], @v2[0]);
end;

function TParallelMiniBatchKMeans.OptimizedCalculateCentroidFromIndexes(const vectorIndexes: TIntegerDynArray): TDCTFloatVector;
var
  weightsSum, w: Int64;
  wmean: TDCTFloatVector;
  i, j, vectorIndex: Integer;
  invWeightsSum: TFloat;
begin
  FillChar(wmean, SizeOf(wmean), 0);

  if Length(vectorIndexes) = 0 then
    Exit(wmean);

  weightsSum := 0;
  for i := 0 to High(vectorIndexes) do
  begin
    vectorIndex := vectorIndexes[i];

    w := FWeights[vectorIndex];
    weightsSum += w;

    for j := 0 to CDCTVectorSize - 1 do
      wmean[j] := wmean[j] + w * FImages[vectorIndex][j];
  end;

  invWeightsSum := 1.0 / weightsSum;
  for i := 0 to CDCTVectorSize - 1 do
    wmean[i] := wmean[i] * invWeightsSum;

  Result := wmean;
end;

function TParallelMiniBatchKMeans.IndexOfClosestCentroid(const point: TDCTVector): Integer;
var
  minimumDistance, distanceFromCentroid: Cardinal;
  index: Integer;
  i: Integer;
begin
  minimumDistance := High(Cardinal);
  index := 0;
  for i := 0 to High(centroids) do
  begin
    distanceFromCentroid := MinimumEuclideanDistance(point, centroids[i], minimumDistance);
    if distanceFromCentroid < minimumDistance then
    begin
      minimumDistance := distanceFromCentroid;
      index := i;
    end;
  end;
  Result := index;
end;

function TParallelMiniBatchKMeans.ReturnClusterElementsIndexes(const cluster: Integer): TIntegerDynArray;
var
  tempArray: TIntegerDynArray;
  i, count: Integer;
begin
  SetLength(tempArray, Length(FClusters));
  count := 0;
  for i := 0 to High(FClusters) do
    if FClusters[i] = cluster then
    begin
      tempArray[count] := i;
      Inc(count);
    end;
  SetLength(tempArray, count);
  Result := tempArray;
end;

function TParallelMiniBatchKMeans.ReturnMiniBatchClusterElementsIndexes(
  const cluster: Integer; var weightsSum: UInt64): TIntegerDynArray;
var
  tempArray: TIntegerDynArray;
  i, idx, count: Integer;
begin
  SetLength(tempArray, Length(FMiniBatch));
  count := 0;
  weightsSum := 0;
  for i := 0 to High(FMiniBatch) do
  begin
    idx := FMiniBatch[i];
    if FClusters[idx] = cluster then
    begin
      tempArray[count] := idx;
      Inc(count);
      Inc(weightsSum, FWeights[idx]);
    end;
  end;
  SetLength(tempArray, count);
  Result := tempArray;
end;

function TParallelMiniBatchKMeans.MeanClusteringError: Double;
var
  imageDists: array of Double;

  procedure DoImage(Index: PtrInt; Data: Pointer);
  begin
    imageDists[Index] := EuclideanDistance(FImages[Index], centroids[FClusters[Index]]);
  end;

begin
  SetLength(imageDists, Length(FImages));

  FMTPool.DoLocalProc(@DoImage, 0, High(FImages));

  Result := Mean(imageDists);
end;

procedure TParallelMiniBatchKMeans.SelectMiniBatch(k: Integer);
var
  auxVector: TIntegerDynArray;
  i, j: UInt64;
  temp: Integer;
begin
  SetLength(auxVector, Length(FImages));
  for i := 0 to High(auxVector) do
    auxVector[i] := i;

  for i := High(auxVector) downto 1 do
  begin
    j := FRngMB.randInt() mod (i + 1);
    temp := auxVector[i];
    auxVector[i] := auxVector[j];
    auxVector[j] := temp;
  end;

  SetLength(auxVector, k);
  FMiniBatch := auxVector;
end;

procedure TParallelMiniBatchKMeans.InitFarthestFirst;
var
  lastCentroid: Integer;
  minDistances: array of Int64;
  chosen: TBooleanDynArray;

  procedure DoImage(Index: PtrInt; Data: Pointer);
  var
    d: Int64;
  begin
    if not chosen[Index] then
    begin
      d := MinimumEuclideanDistance(FImages[Index], centroids[lastCentroid], minDistances[Index] div FWeights[Index]);
      minDistances[Index] := Min(minDistances[Index], d * FWeights[Index]);
    end;
  end;

var
  first, pct, lastPct: Integer;
  c, i: Integer;
  v, farthest: Int64;
  nextCentroidIndex: Integer;
begin
  SetLength(FCentroids, FNumberOfCentroids);
  SetLength(minDistances, Length(FImages));
  SetLength(chosen, Length(FImages));

  for i := 0 to High(minDistances) do
    minDistances[i] := High(Cardinal) * FWeights[i];

  first := 0;
  centroids[0] := FImages[first];
  lastPct := 0;
  lastCentroid := 0;

  for c := 1 to FNumberOfCentroids - 1 do
  begin
    FMTPool.DoLocalProc(@DoImage, 0, High(FImages));

    farthest := Low(Int64);
    nextCentroidIndex := -1;
    for i := 0 to High(minDistances) do
    begin
      v := minDistances[i];
      if (v > farthest) and not chosen[i] then
      begin
        farthest := v;
        nextCentroidIndex := i;
      end;
    end;

    centroids[c] := FImages[nextCentroidIndex];
    chosen[nextCentroidIndex] := True;
    lastCentroid := c;

    pct := Round((c + 1) * 100.0 / FNumberOfCentroids);
    if pct > lastPct then
    begin
      Write(FVerboseTag, 'Init... ', pct:3, '%', #13);
      lastPct := pct;
    end;
  end;
end;

procedure TParallelMiniBatchKMeans.AssignWholeDataset;

  procedure DoImg(Index: PtrInt; Data: Pointer);
  begin
    FClusters[Index] := IndexOfClosestCentroid(FImages[Index]);
  end;

begin
  FMTPool.DoLocalProc(@DoImg, 0, High(FImages));
end;

procedure TParallelMiniBatchKMeans.AssignmentStep;

  procedure DoMB(Index: PtrInt; Data: Pointer);
  var
    targetIdx: Integer;
  begin
    targetIdx := FMiniBatch[Index];
    FClusters[targetIdx] := IndexOfClosestCentroid(FImages[targetIdx]);
  end;

begin
  FMTPool.DoLocalProc(@DoMB, 0, High(FMiniBatch));
end;

procedure TParallelMiniBatchKMeans.UpdateStep;

  procedure DoCentroid(Index: PtrInt; Data: Pointer);
  var
    j: Integer;
    batchIdxs: TIntegerDynArray;
    batchWSum: UInt64;
    eta: TFloat;
    batchWMean: TFloatVector;
  begin
    batchIdxs := ReturnMiniBatchClusterElementsIndexes(Index, batchWSum);
    if batchWSum = 0 then
      Exit;

    FVX[Index] := FVX[Index] + batchWSum;
    eta := batchWSum / FVX[Index];
    batchWMean := OptimizedCalculateCentroidFromIndexes(batchIdxs);

    for j := 0 to CDCTVectorSize - 1 do
      centroids[Index][j] := Round((1.0 - eta) * centroids[Index][j] + eta * batchWMean[j]);
  end;

begin
  FMTPool.DoLocalProc(@DoCentroid, 0, High(centroids));
end;

class function TParallelMiniBatchKMeans.CompareEuclideanDCTPtr_asm(pa_rcx, pb_rdx: PSmallInt): Cardinal; register;
  assembler;
const
  cUnroll = 32;
label
  loop;
asm
  push rcx
  push rdx

  sub rsp, 16 * 5
  movdqu oword ptr [rsp],       xmm0
  movdqu oword ptr [rsp + $10], xmm1
  movdqu oword ptr [rsp + $20], xmm2
  movdqu oword ptr [rsp + $30], xmm3
  movdqu oword ptr [rsp + $40], xmm4

  // unrolled by cUnroll

  pxor xmm0, xmm0
  mov al, (CDCTVectorSize / cUnroll)

loop:

  movdqu xmm1, oword ptr [rcx]
  movdqu xmm2, oword ptr [rcx + $10]
  movdqu xmm3, oword ptr [rcx + $20]
  movdqu xmm4, oword ptr [rcx + $30]

  psubsw xmm1, oword ptr [rdx]
  psubsw xmm2, oword ptr [rdx + $10]
  psubsw xmm3, oword ptr [rdx + $20]
  psubsw xmm4, oword ptr [rdx + $30]

  pmaddwd xmm1, xmm1
  pmaddwd xmm2, xmm2
  pmaddwd xmm3, xmm3
  pmaddwd xmm4, xmm4

  paddd xmm1, xmm2
  paddd xmm3, xmm4

  paddd xmm1, xmm3

  paddd xmm0, xmm1

  lea rcx, [rcx + $40]
  lea rdx, [rdx + $40]

  dec al
  jnz loop

  // end

  phaddd xmm0, xmm0
  phaddd xmm0, xmm0

  movd eax, xmm0

  movdqu xmm0,  oword ptr [rsp]
  movdqu xmm1,  oword ptr [rsp + $10]
  movdqu xmm2,  oword ptr [rsp + $20]
  movdqu xmm3,  oword ptr [rsp + $30]
  movdqu xmm4,  oword ptr [rsp + $40]
  add rsp, 16 * 5

  pop rdx
  pop rcx
end;

procedure TParallelMiniBatchKMeans.Run;
var
  iteration: Integer;
  error, psnrDelta, psnr, previousPSNR: Double;
begin
  InitFarthestFirst;
  AssignWholeDataset;

  psnrDelta := Infinity;
  previousPSNR := Infinity;
  iteration := 0;

  while True do
  begin
    SelectMiniBatch(FMiniBatchSize);
    AssignmentStep;
    UpdateStep;

    error := MeanClusteringError * (cTileDCTSize / CDCTVectorSize);
    psnr := EuclideanToPSNR(error);

    if not IsInfinite(psnrDelta) and not IsInfinite(previousPSNR) then
      psnrDelta := lerp(psnrDelta, psnr - previousPSNR, 0.1);

    if IsInfinite(psnrDelta) and not IsInfinite(previousPSNR) then
      psnrDelta := psnr - previousPSNR;

    previousPSNR := psnr;

    Inc(iteration);

    Write(FVerboseTag, 'Iteration: ', iteration:4, ' PSNR: ', psnr:10:6, ' Delta: ', psnrDelta:10:6, #13);
    if FVerbose then
      WriteLn;

    if ((iteration >= 100) or (psnrDelta = 0.0)) and (psnrDelta < cPSNRPrecision) then
      Break;
  end;

  AssignWholeDataset;

  if not FVerbose then
    WriteLn
  else
    WriteLn(FVerboseTag, 'Number of iterations: ', iteration:4);
end;

end.
