unit tilingencoder;

{$mode ObjFPC}{$H+}
{$ModeSwitch advancedrecords}
{$TYPEDADDRESS ON}
{$CODEALIGN LOCALMIN=16}
{$PACKSET 1}

interface

uses
  windows, Classes, SysUtils, strutils, types, Math, FileUtil, typinfo, zstream, IniFiles, Graphics,
  IntfGraphics, FPimage, FPCanvas, FPWritePNG, GraphType, fgl, bufstream,
  tbbmalloc, extern, utils, powell, mtpool, ParallelMiniBatchKMeans, kmodes;
type
  TEncoderStep = (esAll = -1, esLoad = 0, esPreparePalettes, esDither, esPredict, esReduce, esReconstruct, esReindex, esSave);
  TKeyFrameReason = (kfrNone, kfrManual, kfrLength, kfrDecorrelation, kfrEuclidean);
  TRenderPage = (rpNone, rpInput, rpOutput, rpTiles);
  TPsyVisMode = (pvsDCT, pvsWeightedDCT, pvsWavelets_Legacy, pvsSpeDCT, pvsWeightedSpeDCT, pvsPSNRHVS);
  TCroppingMode = (cmZoom, cmLetterbox, cmPanAndScan);

const
  cEncoderStepLen: array[TEncoderStep] of Integer = ({esAll} -1, {esLoad} 5, {esPreparePalettes} 4, {esDither} 2, {esPredict} 1, {esReduce} 4, {esReconstruct} 2, {esReindex} 3, {esSave} 1);

type
  // GliGli's TileMotion header structs and commands

  TGTMHeader = packed record
    FourCC: array[0..3] of AnsiChar; // ASCII "GTMv"
    RIFFSize: Cardinal;
    WholeHeaderSize: Cardinal; // including TGTMKeyFrameInfo and all
    EncoderVersion: Cardinal;
    FramePixelWidth: Cardinal;
    FramePixelHeight: Cardinal;
    KFCount: Cardinal;
    FrameCount: Cardinal;
    AverageBytesPerSec: Cardinal;
    KFMaxBytesPerSec: Cardinal;
    PSNRHVS: Cardinal; // in 1 / 1000000 of dB
  end;

  TGTMKeyFrameInfo = packed record
    FourCC: array[0..3] of AnsiChar; // ASCII "GTMk"
    RIFFSize: Cardinal;
    KFIndex: Cardinal;
    FrameIndex: Cardinal;
    RawSize: Cardinal;
    CompressedSize: Cardinal;
    TimeCodeMillisecond: Cardinal;
    PSNRHVS: Cardinal; // in 1 / 1000000 of dB
  end;

  // Commands Description:
  // =====================
  //
  // PredictedTileOffsets6x6:          data -> none; commandBits -> y offset (6 bits); x offset (6 bits)
  // PredictedTileOffsets8x8:          data -> x offset (8 bits); y offset (8 bits); commandBits -> none (10 bits); backbuffer offset - 1 (2 bits)
  // PredictedTileBlending8x8:         data -> blending additive weight (8 bits) (256 + w); blending alpha (8 bits); commandBits -> none (10 bits); backbuffer offset - 1 (2 bits)
  // PredictedOffsetBlock0x0:          data -> none; commandBits -> block size in tiles - 1 (12 bits)
  // GlobalTile16:                     data -> global tile index (16 bits); commandBits -> none (10 bits); V mirror (1 bit); H mirror (1 bit)
  // GlobalTile32:                     data -> global tile index (32 bits); commandBits -> none (10 bits); V mirror (1 bit); H mirror (1 bit)
  // KeyFrmTile16:                     data -> keyframe tile index (16 bits); commandBits -> none (10 bits); V mirror (1 bit); H mirror (1 bit)
  // KeyFrmTile32:                     data -> keyframe tile index (32 bits); commandBits -> none (10 bits); V mirror (1 bit); H mirror (1 bit)
  // PalTile:                          data -> tile index (32 bits); palette index (16 bits); commandBits -> none (9 bits); is keyframe tile (1 bit); V mirror (1 bit); H mirror (1 bit)
  //
  // (insert new commands here...)
  //
  // FrameEnd:                         data -> none; commandBits -> none (11 bits); is keyframe end (1 bit)
  // LoadPalette:                      data -> palette index (16 bits); { RGBA bytes (32bits) } * indexes count; commandBits -> palette format (0: RGBA32) (6 bits); indexes count per palette - 1 (6 bits)
  // TileSet:                          data -> start tile (32 bits); end tile (32 bits); { palette index (16 bits) } * count; { indexes per pixel (64 [bytes] / [nibbles, ie: 103254...]) } * count; commandBits -> none (10 bits); is nibble coded (1 bit); is keyframe tileset (1 bit)
  // SetDimensions:                    data -> width in tiles (32 bits); height in tiles (32 bits); frame length in nanoseconds (32 bits) (2^32-1: still frame); global tile count (32 bits); maximum key frame tile count (32 bits); commandBits -> none (12 bits)
  // ExtendedCommand:                  data -> following bytes count (32 bits); custom commands, proprietary extensions, ...; commandBits -> extended command index (12 bits)

  TGTMCommand = (
    gtPredictedTileOffsets6x6 = 0,
    gtPredictedTileOffsets8x8 = 1,
    gtPredictedTileBlending8x8 = 2,
    gtPredictedOffsetBlock0x0 = 3,
    gtGlobalTile16 = 4,
    gtGlobalTile32 = 5,
    gtKeyFrmTile16 = 6,
    gtKeyFrmTile32 = 7,
    gtPalTile = 8,

    gtFrameEnd = 11,
    gtLoadPalette = 12,
    gtTileSet = 13,
    gtSetDimensions = 14,
    gtExtendedCommand = 15
  );

  PIntegerDynArray = ^TIntegerDynArray;
  PBoolean = ^Boolean;
  PPBoolean = ^PBoolean;

  TIntegerList=specialize TFPGList<Integer>;
  TFloatFloatFunction = function(x: TFloat; Data: Pointer): TFloat;

  PTile = ^TTile;
  PPTile = ^PTile;

  PTileDynArray = array of PTile;
  PTileDynArray2 = array of PTileDynArray;

  TRGBPixels = array[0..(cTileWidth - 1),0..(cTileWidth - 1)] of Integer;
  TPalPixels = array[0..(cTileWidth - 1),0..(cTileWidth - 1)] of Byte;
  PRGBPixels = ^TRGBPixels;
  PPalPixels = ^TPalPixels;

  TCpnPixels = array[0..cColorCpns-1, 0..cTileWidth-1,0..cTileWidth-1] of Single;
  TCpnPixelsDouble = array[0..cColorCpns-1, 0..cTileWidth-1,0..cTileWidth-1] of Double;

  PCpnPixels = ^TCpnPixels;
  TPCpnPixelsDynArray = array of PCpnPixels;

  ETilingEncoderGTMReloadError = class(Exception);

  { TTile }

  TTile = packed record // /!\ update TTileHelper.CopyFrom each time this structure is changed /!\
    UseCount: Cardinal;
    TmpIndex, MergeIndex, KFIndex: Integer;
    PalIdx: Integer;
    Error: Cardinal;
    Flags: set of (tfActive, tfHasRGBPixels, tfHasPalPixels, tfHMirror_Initial, tfVMirror_Initial);
  end;

  { TTileHelper }

  TTileHelper = record helper for TTile
  private
    function GetActive: Boolean;
    function GetHasPalPixels: Boolean;
    function GetHasRGBPixels: Boolean;
    function GetHMirror_Initial: Boolean;
    function GetVMirror_Initial: Boolean;
    procedure SetActive(AValue: Boolean);
    procedure SetHasPalPixels(AValue: Boolean);
    procedure SetHasRGBPixels(AValue: Boolean);
    procedure SetHMirror_Initial(AValue: Boolean);
    procedure SetVMirror_Initial(AValue: Boolean);
  public
    function GetRGBPixelsPtr: PRGBPixels;
    function GetPalPixelsPtr: PPalPixels;

    function GetRGBPixels(y, x: Integer): Integer;
    function GetPalPixels(y, x: Integer): Byte;
    procedure SetRGBPixels(y, x: Integer; value: Integer);
    procedure SetPalPixels(y, x: Integer; value: Byte);

    class procedure Defaults(var ATile: TTile); static;
    class function Array1DNew(x: Integer; ARGBPixels, APalPixels: Boolean): PTileDynArray; static;
    class procedure Array1DDispose(var AArray: PTileDynArray); static;
    class procedure Array1DRealloc(var AArray: PTileDynArray; ANewX: integer); static;
    class function New(ARGBPixels, APalPixels: Boolean): PTile; static;
    class procedure Dispose(var ATile: PTile); static;
    procedure CopyFrom(const ATile: TTile);
    procedure CopyPalPixelsFrom(const ATile: TTile);
    procedure CopyPalPixels(const APalPixels: TPalPixels); overload;
    procedure CopyPalPixels(const APalPixels: TByteDynArray); overload;
    procedure CopyRGBPixels(const ARGBPixels: TRGBPixels); overload;
    procedure CopyPalPixels(const AFrameBuffer: TByteDynArray2; AY, AX: Integer); overload;
    procedure BlitPalPixels(const AFrameBuffer: TByteDynArray2; AVMirror, AHMirror: Boolean; AY, AX: Integer);
    procedure ClearPalPixels;
    procedure ClearRGBPixels;
    procedure ClearPixels;
    procedure ExtractPalPixels(AArray: PFloat);
    procedure LoadPalPixels(AArray: PFloat);
    function ComparePalPixelsTo(const ATile: TTile): Integer;
    function CompareRGBPixelsTo(const ATile: TTile): Integer;
    function CompareRGBColorsTo(const ATile: TTile): Double;

    property RGBPixels[y, x: Integer]: Integer read GetRGBPixels write SetRGBPixels;
    property PalPixels[y, x: Integer]: Byte read GetPalPixels write SetPalPixels;

    property Active: Boolean read GetActive write SetActive;
    property HasRGBPixels: Boolean read GetHasRGBPixels write SetHasRGBPixels;
    property HasPalPixels: Boolean read GetHasPalPixels write SetHasPalPixels;
    property HMirror_Initial: Boolean read GetHMirror_Initial write SetHMirror_Initial;
    property VMirror_Initial: Boolean read GetVMirror_Initial write SetVMirror_Initial;
  end;

  { TTileMapItem }

  TTileMapItem = packed record
    TileIdx: Integer; // 4
    PalIdx: Integer; // 4
    Error: Cardinal; // 4
    MotionX, MotionY: ShortInt;
    MotionBackBufferOffset: Byte;
    Flags: set of (tmfHMirror, tmfVMirror, tmfPredicted); // 1
  end;

{$if SizeOf(TTileMapItem) <> 16}
  {$error misaligned SizeOf(TTileMapItem) !}
{$endif}

  PTileMapItem = ^TTileMapItem;

  TTileMapItems = array of TTileMapItem;
  TTileMapItems2 = array of TTileMapItems;

  { TTileMapItemHelper }

  TTileMapItemHelper = record helper for TTileMapItem
  private
    function GetIsMotion: Boolean;
    function GetIsSmoothed: Boolean;
    function GetVMirror: Boolean;
    procedure SetVMirror(AValue: Boolean);
    function GetHMirror: Boolean;
    procedure SetHMirror(AValue: Boolean);
    function GetIsPredicted: Boolean;
    procedure SetIsPredicted(AValue: Boolean);
  public
    procedure Reset(AKeepPalIdxs, AKeepMirrors: Boolean);

    property IsPredicted: Boolean read GetIsPredicted write SetIsPredicted;
    property IsMotion: Boolean read GetIsMotion;
    property IsSmoothed: Boolean read GetIsSmoothed;
    property HMirror: Boolean read GetHMirror write SetHMirror;
    property VMirror: Boolean read GetVMirror write SetVMirror;
  end;

  { TTilingDataset }

  TTilingDataset = record
    KNNSize: Integer;
    Dataset: TSmallIntDynArray;
    DatasetPtrs: array of PDCTScalar;
    ANN: PANNkdtree;
  end;

  PTilingDataset = ^TTilingDataset;

  { TGRPSNRData }

  TGRPSNRData = record
    OnTileCount: Boolean;
    MeanPSNR: Double;
    KFFFGrowFactor: Double;
    GlobalUnpredictedTileCount: Integer;
    KFFFUnpredictedTileCount: TIntegerDynArray;
  end;

  PGRPSNRData = ^TGRPSNRData;

  { TMixingPlan }

  TMixingPlan = record
    // static
    LumaPal: array of Integer;
    Remap: array of Byte;
    Y2Palette: array of array[0..3] of Integer;
    Y2MixedColors: Integer;
  end;

  TTilingEncoder = class;
  TKeyFrame = class;

  { TPalette }

  TPalette = record
    UseCount: Integer;
    PalIdx_Initial: Integer;
    PaletteRGB: TIntegerDynArray;
    MixingPlan: TMixingPlan;
    DetailedPalette: TDetailedPalette;
  end;

  TPaletteArray = array of TPalette;

  { TFrameBuffer }

  TFrameBuffer = class
    FrameBuffer: TByteDynArray3;
    CurBufferIndex: Integer;

    constructor Create(ABufferCount, AHeight, AWidth: Integer);

    function GetBuffer(ARelativeIndex: Integer): TByteDynArray2; overload;
    function GetBuffer: TByteDynArray2; overload;
    procedure AdvanceFrame;
  end;

  { TDCTBuffer }

  TDCTBuffer = class
    DCTBuffer: TDCTDynArray3;
    CurBufferIndex: Integer;

    constructor Create(ABufferCount, APaletteCount, ASize: Integer);

    function GetBuffer(ARelativeIndex: Integer): TDCTDynArray2; overload;
    function GetBuffer: TDCTDynArray2; overload;
    procedure AdvanceFrame;
  end;

  { TFrame }

  TFrame = class
  const
    CFrameTilesHaveRGBPixels = True;
    CFrameTilesHavePalPixels = True;
    CFrameTileSize = SizeOf(TTile) + SizeOf(TRGBPixels) * Ord(CFrameTilesHaveRGBPixels) + SizeOf(TPalPixels) * Ord(CFrameTilesHavePalPixels);
  public
    Encoder: TTilingEncoder;
    PKeyFrame: TKeyFrame;
    Index: Integer;

    TileMap: TTileMapItems2;

    InterframeCorrelationData: TFloatDynArray2;
    InterframeCorrelation: TFloat; // with previous frame
    InterframeCorrelationEvent: THandle;
    LoadFromImageFinishedEvent: THandle;

    FrameTiles: PTileDynArray;
    FrameTilesRefCount: Integer;
    FrameTilesEvent: THandle;
    FrameTilesLock: TSpinlock;
    CompressedFrameTiles: TMemoryStream;

    IntraReducedTiles: PTileDynArray;
    IntraReducedTileIndexes: TIntegerDynArray2;

    PSNRPenalties: TFloatDynArray;

    constructor Create(AParent: TTilingEncoder; AIndex: Integer);
    destructor Destroy; override;

    function PrepareInterFrameData: TFloatDynArray2;
    procedure AsyncLoadFromImage;

    procedure CompressFrameTiles;
    procedure AcquireFrameTiles;
    procedure ReleaseFrameTiles;

    function GetUsedTileCount: Integer;
    procedure ResetTileMap(AKeepPalIdxs, AKeepMirrors: Boolean);

    function GetUnpredictedTileCount: Integer;

    procedure GetPredictExtents(ARadius, ADY, ADX: Integer; out oxmn, oxmx, oymn, oymx: Integer);

    procedure PredictTileMotion(ARadius, ABackBufferOffset, ADY, ADX: Integer; ATMI: PTileMapItem; const ADCT: TDCT;
      const ADCTs: TDCTDynArray2; const APenaltyLUT: TCardinalDynArray);
    procedure PredictTileIntra(ADY, ADX: Integer; ATMI: PTileMapItem; const ADCT: TDCT; const ADCTs: TDCTDynArray2);

    // processes

    procedure LoadFromImage(AImageWidth, AImageHeight: Integer; AImage: PInteger);
    procedure PrepareDCTs(AMTPool: TMTPool; const ADCTs: TDCTDynArray2; const ABuffer: TByteDynArray2);
    procedure Predict(AMTPool: TMTPool;ARadius, ABackBufferOffset: Integer; ADCTBuffer: TDCTBuffer; AFrameBuffer: TFrameBuffer);
    procedure Reconstruct(AMTPool: TMTPool);
    procedure PredictedBlit(AMTPool: TMTPool; AFrameBuffer: TFrameBuffer);
    procedure DirectBlit(AMTPool: TMTPool; const ABuffer: TByteDynArray2);
    procedure IntraReduce(ATargetTileCount: Integer);
  end;

  TFrameArray =  array of TFrame;

  { TKeyFrame }

  TKeyFrame = class
    Encoder: TTilingEncoder;
    Index, StartFrame, EndFrame, FrameCount: Integer;
    Reason: TKeyFrameReason;

    Palettes: TPaletteArray;

    ReconstructFramesLeft: Integer;
    ReconstructPSNRCml: Double;
    ReconstructLock: TSpinlock;
    ReconstructPSNR: Double;

    procedure DoPalettization;
    procedure BuildQuantizeDataset(APalIdx: Integer; var ADataset: TDoubleDynArray2; var AWeights: TCardinalDynArray);
    procedure QuantizeUsingYakmo(const ADataset: TDoubleDynArray2; const AWeights: TCardinalDynArray; APalIdx, AColorCount: Integer);
    procedure QuantizePosterizerBased(APalIdx: Integer);
    procedure DoQuantization(APalIdx: Integer);
    procedure MakeShadowPalettes;

    procedure LogPSNR;

    constructor Create(AParent: TTilingEncoder; AIndex, AStartFrame, AEndFrame: Integer);
    destructor Destroy; override;
  end;

  TKeyFrameArray =  array of TKeyFrame;

  TTilingEncoderProgressEvent = procedure(ASender: TTilingEncoder; APosition, AMax: Integer; AHourGlass: Boolean) of object;

  { TTilingEncoder }

  TTilingEncoder = class
  private
    // encoder state variables

    FCS: TRTLCriticalSection;
    FKeyFramesLeft: Integer;
    FReconstructPSNR: Double;

    FGamma: array[0..1] of TFloat;
    FGammaCorLut: array[-1..1, 0..High(Byte)] of TFloat;
    FDCTLut:array[TPsyVisMode, 0..cUnrolledDCTSize - 1] of TFloat;
    FInvDCTLutDouble:array[TPsyVisMode, 0..cUnrolledDCTSize - 1] of Double;
    FDCTSnake: array[0 .. cTileDCTSize - 1] of Integer;

    FTiles: PTileDynArray;
    FKeyFrames: TKeyFrameArray;
    FFrames: TFrameArray;

    FTilingDataset: PTilingDataset;

    // video properties

    FLoadedInputPath: String;
    FTileMapWidth: Integer;
    FTileMapHeight: Integer;
    FTileMapSize: Integer;
    FScreenWidth: Integer;
    FScreenHeight: Integer;
    FFramesPerSecond: Double;

    // settings

    FInputFileName: String;
    FOutputFileName: String;
    FStartFrame: Integer;
    FFrameCountSetting: Integer;
    FCropping: TCroppingMode;
    FScaling: Double;
    FPaletteSize: Integer;
    FPaletteCountSetting: Integer;
    FMotionPredictRadius: Integer;
    FMotionPredictMaxBufferedFrames: Integer;
    FDitheringMode: TPsyVisMode;
    FDitheringUseThomasKnoll: Boolean;
    FDitheringYliluoma2MixedColors: Integer;
    FGlobalTilingTileCount: Integer;
    FGlobalTilingQualityBasedTileCount: Double;
    FMaxThreadCount: Integer;
    FShotTransMaxSecondsPerKF: Double;
    FShotTransMinSecondsPerKF: Double;
    FShotTransCorrelLoThres: Double;

    // GUI state variables

    FRenderPredicted: Boolean;
    FRenderFrameIndex: Integer;
    FRenderOuptutFrameIndex: Integer;
    FRenderPage: TRenderPage;
    FRenderPsychoVisualQuality: Double;
    FRenderTitleText: String;
    FRenderUseGamma: Boolean;
    FRenderMirrored: Boolean;
    FRenderPaletteIndex: Integer;
    FRenderPlaying: Boolean;
    FRenderOutputDithered: Boolean;
    FRenderTilePage: Integer;
    FRenderFrameBuffer: TFrameBuffer;
    FOutputBitmap: TBitmap;
    FInputBitmap: TBitmap;
    FTilesBitmap: TBitmap;
    FOnProgress: TTilingEncoderProgressEvent;
    FProgressStep: TEncoderStep;
    FProgressAllStartTime, FProgressProcessStartTime, FProgressPrevTime: Int64;
    FRenderOutputDirty: Boolean;

    FProgressSyncPos, FProgressSyncMax: Integer;
    FProgressSyncHG: Boolean;

    function GetFrameCount: Integer;
    function GetKeyFrameCount: Integer;
    function GetPaletteCount: Integer;
    function GetTiles: PTileDynArray;
    function GetRenderGammaValue: Double;
    function GetRenderTilePageCount: Integer;
    procedure SetDitheringYliluoma2MixedColors(AValue: Integer);
    procedure SetFrameCountSetting(AValue: Integer);
    procedure SetFramesPerSecond(AValue: Double);
    procedure SetMaxThreadCount(AValue: Integer);
    procedure SetPaletteCountSetting(AValue: Integer);
    procedure SetPaletteSize(AValue: Integer);
    procedure SetMotionPredictRadius(AValue: Integer);
    procedure SetMotionPredictMaxBufferedFrames(AValue: Integer);
    procedure SetGlobalTilingQualityBasedTileCount(AValue: Double);
    procedure SetGlobalTilingTileCount(AValue: Integer);
    procedure SetRenderFrameIndex(AValue: Integer);
    procedure SetRenderGammaValue(AValue: Double);
    procedure SetRenderMirrored(AValue: Boolean);
    procedure SetRenderOutputDithered(AValue: Boolean);
    procedure SetRenderPage(AValue: TRenderPage);
    procedure SetRenderPaletteIndex(AValue: Integer);
    procedure SetRenderPredicted(AValue: Boolean);
    procedure SetRenderTilePage(AValue: Integer);
    procedure SetRenderUseGamma(AValue: Boolean);
    procedure SetShotTransCorrelLoThres(AValue: Double);
    procedure SetShotTransMaxSecondsPerKF(AValue: Double);
    procedure SetShotTransMinSecondsPerKF(AValue: Double);
    procedure SetStartFrame(AValue: Integer);

    function PearsonCorrelation(const x: TFloatDynArray; const y: TFloatDynArray): TFloat;

    function GetSettings: AnsiString;
    procedure SetSettings(ASettings: AnsiString);
    procedure ProgressRedraw(ASubStepIdx: Integer; AReason: String; AProgressStep: TEncoderStep = esAll; AThread: TThread = nil);
    procedure SyncProgress;

    function GammaCorrect(lut: Integer; x: Byte): TFloat; inline;
    function GammaUncorrect(lut: Integer; x: TFloat): Byte; inline;

    procedure ConvertToCpnPixels(const ATile: TTile; FromPal, UseLAB, VMirror, HMirror: Boolean; const APalette: TIntegerDynArray; out ACpnPixels: TCpnPixels); inline;
    procedure ComputeCpnPixelsPsyVisFeatures(const ACpnPixel: TCpnPixels; Mode: TPsyVisMode; ColorCpns: Integer; ADCT: PDCTScalar); inline;
    procedure ComputeCpnPixelsPsyVisFeaturesDouble(const ACpnPixel: TCpnPixels; Mode: TPsyVisMode; ColorCpns: Integer; ADCT: PDouble); inline;

    procedure ComputeTilePsyVisFeatures(const ATile: TTile; Mode: TPsyVisMode; FromPal, UseLAB, VMirror, HMirror: Boolean;
     ColorCpns: Integer; const APalette: TIntegerDynArray; ADCT: PDCTScalar); inline; overload;
    procedure ComputeTilePsyVisFeaturesDouble(const ATile: TTile; Mode: TPsyVisMode; FromPal, UseLAB, VMirror, HMirror: Boolean;
     ColorCpns: Integer; const APalette: TIntegerDynArray; ADCT: PDouble); inline; overload;
    procedure ComputeInvTilePsyVisFeatures(DCT: PDouble; Mode: TPsyVisMode; UseLAB: Boolean; ColorCpns: Integer; var ATile: TTile);

    procedure ComputePalTilePsyVisFeatures(APalPixels: PByte; AFeatures: PDouble);

    generic procedure WaveletGS<T, PT>(Data: PT; Output: PT; dx, dy, depth: cardinal);
    generic procedure DeWaveletGS<T, PT>(wl: PT; pic: PT; dx, dy, depth: longint);

    // Dithering algorithms ported from http://bisqwit.iki.fi/story/howto/dither/jy/

    class function ColorCompare(r1, g1, b1, r2, g2, b2: Double): Double;
    procedure PreparePlan(var Plan: TMixingPlan; const pal: array of Integer);
    procedure TerminatePlan(var Plan: TMixingPlan);
    function DeviseBestMixingPlanYliluoma(var Plan: TMixingPlan; col: Integer; var List: array of Byte): Integer;
    procedure DeviseBestMixingPlanThomasKnoll(var Plan: TMixingPlan; col: Integer; var List: array of Byte);

    function GetTileCount(AActiveOnly: Boolean): Integer;
    procedure DitherTile(var ATile: TTile; var Plan: TMixingPlan);
    class function GetTileHighestSameIndexCount(const ATile: TTile): Byte;
    class function GetTileZoneSum(const ATile: TTile; AOnPal: Boolean; x, y, w, h: Integer): Integer;
    class procedure GetTileHVMirrorHeuristics(const ATile: TTile; AOnPal: Boolean; out AHMirror, AVMirror: Boolean);
    class procedure HMirrorTile(var ATile: TTile; APalOnly: Boolean = False);
    class procedure VMirrorTile(var ATile: TTile; APalOnly: Boolean = False);

    procedure InitLuts;
    procedure ClearAll(AKeepFrames: Boolean);
    procedure ReframeUI(AWidth, AHeight: Integer);
    procedure InitFrames(AFrameCount: Integer);
    procedure LoadInputVideo;
    procedure FindKeyFrames(AManualMode: Boolean);

    function GRPSNR(x: Double; Data: Pointer): Double;
    function SolveTileCount(ATileCount: Integer): TGRPSNRData;
    procedure TransferTiles;

    procedure PrepareReconstruct(AKFIdx: Integer);
    procedure FinishReconstruct;

    function MinimizeOP(const x: TDoubleDynArray; data: Pointer): Double;
    procedure OptimizePalettes;

    procedure ReindexTiles(OnRGBPixels: Boolean);
    procedure MakeTilesUnique(OnRGBPixels: Boolean);
    procedure InitMergeTiles;
    procedure FinishMergeTiles;
    procedure MergeTiles(const TileIndexes: TIntegerDynArray; TileCount: Integer; BestTileIdx: Int64);

    procedure RenderFrame(AFrameIndex: Integer; APage: TRenderPage);

    procedure SaveStream(AStream: TStream);

    // processes

    procedure Load;
    procedure PreparePalettes;
    procedure Dither;
    procedure PredictMotion;
    procedure Reduce;
    procedure Reconstruct;
    procedure Reindex(AStep: TEncoderStep);
    procedure Save;
  public
    // constructor / destructor

    constructor Create;
    destructor Destroy; override;

    // functions

    procedure Run(AStep: TEncoderStep = esAll);
    procedure RunRange(AStartStep, AEndStep: TEncoderStep);

    procedure Render;
    procedure GeneratePNGs(AInput: Boolean);
    procedure GenerateY4M(AFileName: String; AInput: Boolean);
    procedure SaveSettings(ASettingsFileName: String);
    procedure LoadSettings(ASettingsFileName: String);
    procedure LoadDefaultSettings;

    procedure ReloadGTM(AFileName: String; AloadSettingsOnly: Boolean);

    procedure Test;

    // encoder state variables

    property Tiles: PTileDynArray read GetTiles;
    property KeyFrames: TKeyFrameArray read FKeyFrames;
    property Frames: TFrameArray read FFrames;

    // video properties

    property ScreenWidth: Integer read FScreenWidth;
    property ScreenHeight: Integer read FScreenHeight;
    property FramesPerSecond: Double read FFramesPerSecond write SetFramesPerSecond;
    property TileMapWidth: Integer read FTileMapWidth;
    property TileMapHeight: Integer read FTileMapHeight;
    property TileMapSize: Integer read FTileMapSize;
    property FrameCount: Integer read GetFrameCount;
    property KeyFrameCount: Integer read GetKeyFrameCount;
    property PaletteCount: Integer read GetPaletteCount;

    // settings

    property InputFileName: String read FInputFileName write FInputFileName;
    property OutputFileName: String read FOutputFileName write FOutputFileName;
    property StartFrame: Integer read FStartFrame write SetStartFrame;
    property FrameCountSetting: Integer read FFrameCountSetting write SetFrameCountSetting;
    property Cropping: TCroppingMode read FCropping write FCropping;
    property Scaling: Double read FScaling;
    property PaletteSize: Integer read FPaletteSize write SetPaletteSize;
    property PaletteCountSetting: Integer read FPaletteCountSetting write SetPaletteCountSetting;
    property MotionPredictRadius: Integer read FMotionPredictRadius write SetMotionPredictRadius;
    property MotionPredictMaxBufferedFrames: Integer read FMotionPredictMaxBufferedFrames write SetMotionPredictMaxBufferedFrames;
    property DitheringMode: TPsyVisMode read FDitheringMode write FDitheringMode;
    property DitheringUseThomasKnoll: Boolean read FDitheringUseThomasKnoll write FDitheringUseThomasKnoll;
    property DitheringYliluoma2MixedColors: Integer read FDitheringYliluoma2MixedColors write SetDitheringYliluoma2MixedColors;
    property GlobalTilingTileCount: Integer read FGlobalTilingTileCount write SetGlobalTilingTileCount;
    property GlobalTilingQualityBasedTileCount: Double read FGlobalTilingQualityBasedTileCount write SetGlobalTilingQualityBasedTileCount;
    property MaxThreadCount: Integer read FMaxThreadCount write SetMaxThreadCount;
    property ShotTransMaxSecondsPerKF: Double read FShotTransMaxSecondsPerKF write SetShotTransMaxSecondsPerKF;
    property ShotTransMinSecondsPerKF: Double read FShotTransMinSecondsPerKF write SetShotTransMinSecondsPerKF;
    property ShotTransCorrelLoThres: Double read FShotTransCorrelLoThres write SetShotTransCorrelLoThres;

    // GUI state variables

    property RenderPlaying: Boolean read FRenderPlaying write FRenderPlaying;
    property RenderFrameIndex: Integer read FRenderFrameIndex write SetRenderFrameIndex;
    property RenderPredicted: Boolean read FRenderPredicted write SetRenderPredicted;
    property RenderMirrored: Boolean read FRenderMirrored write SetRenderMirrored;
    property RenderOutputDithered: Boolean read FRenderOutputDithered write SetRenderOutputDithered;
    property RenderUseGamma: Boolean read FRenderUseGamma write SetRenderUseGamma;
    property RenderPaletteIndex: Integer read FRenderPaletteIndex write SetRenderPaletteIndex;
    property RenderTilePage: Integer read FRenderTilePage write SetRenderTilePage;
    property RenderTilePageCount: Integer read GetRenderTilePageCount;
    property RenderGammaValue: Double read GetRenderGammaValue write SetRenderGammaValue;
    property RenderPage: TRenderPage read FRenderPage write SetRenderPage;
    property RenderTitleText: String read FRenderTitleText;
    property RenderPsychoVisualQuality: Double read FRenderPsychoVisualQuality;
    property OutputBitmap: TBitmap read FOutputBitmap;
    property InputBitmap: TBitmap read FInputBitmap;
    property TilesBitmap: TBitmap read FTilesBitmap;
    property ProgressStep: TEncoderStep read FProgressStep;
    property OnProgress: TTilingEncoderProgressEvent read FOnProgress write FOnProgress;
  end;

  { TFastPortableNetworkGraphic }

  TFastPortableNetworkGraphic = class(TPortableNetworkGraphic)
    procedure InitializeWriter(AImage: TLazIntfImage; AWriter: TFPCustomImageWriter); override;
  end;


implementation

const
  CGTMCommandsCount = Ord(High(TGTMCommand)) + 1;
  CGTMCommandCodeBits = round(ln(CGTMCommandsCount) / ln(2));
  CGTMCommandBits = 16 - CGTMCommandCodeBits;
  CGTMBlendWeightBaseShift = 8;
  CGTMBlendWeightMax = 127;
  CGTMBlendWeightMin = -CGTMBlendWeightMax - 1;
  CGTMBlendAlphaShift = 8;
  CGTMBlendAlphaMax = (1 shl CGTMBlendAlphaShift) - 1;

  function CompareTileUseCountRev(Item1, Item2, UserParameter:Pointer):Integer;
  var
    t1, t2: PTile;
  begin
    t1 := PPTile(Item1)^;
    t2 := PPTile(Item2)^;

    Result := CompareValue(t2^.UseCount, t1^.UseCount);
    if Result = 0 then
    begin
      if Assigned(UserParameter) then
        Result := t1^.CompareRGBPixelsTo(t2^)
      else
        Result := t1^.ComparePalPixelsTo(t2^);
    end;
  end;

{ TTileMapItemHelper }

function TTileMapItemHelper.GetIsPredicted: Boolean;
begin
  Result := tmfPredicted in Flags;
end;

procedure TTileMapItemHelper.SetIsPredicted(AValue: Boolean);
begin
  if AValue then
    Flags += [tmfPredicted]
  else
    Flags -= [tmfPredicted];
end;

procedure TTileMapItemHelper.Reset(AKeepPalIdxs, AKeepMirrors: Boolean);
begin
  TileIdx := -1;
  if not AKeepPalIdxs then
    PalIdx := -1;
  Error := High(Cardinal);
  MotionX := 0;
  MotionY := 0;
  MotionBackBufferOffset := 0;
  IsPredicted := False;
  if not AKeepMirrors then
    Flags := [];
end;

function TTileMapItemHelper.GetIsMotion: Boolean;
begin
  Result := tmfPredicted in Flags;
end;

function TTileMapItemHelper.GetVMirror: Boolean;
begin
  Result := tmfVMirror in Flags;
end;

procedure TTileMapItemHelper.SetVMirror(AValue: Boolean);
begin
  if AValue then
    Flags += [tmfVMirror]
  else
    Flags -= [tmfVMirror];
end;

function TTileMapItemHelper.GetHMirror: Boolean;
begin
  Result := tmfHMirror in Flags;
end;

procedure TTileMapItemHelper.SetHMirror(AValue: Boolean);
begin
  if AValue then
    Flags += [tmfHMirror]
  else
    Flags -= [tmfHMirror];
end;

function TTileMapItemHelper.GetIsSmoothed: Boolean;
begin
  Result := IsPredicted and ((MotionX = 0) and (MotionY = 0) and (MotionBackBufferOffset = 1));
end;

{ TFastPortableNetworkGraphic }

procedure TFastPortableNetworkGraphic.InitializeWriter(AImage: TLazIntfImage; AWriter: TFPCustomImageWriter);
var
  W: TFPWriterPNG absolute AWriter;
begin
  inherited InitializeWriter(AImage, AWriter);
  W.CompressionLevel := clfastest;
end;

{ TTileHelper }

function TTileHelper.GetActive: Boolean;
begin
  Result := tfActive in Flags;
end;

function TTileHelper.GetHasPalPixels: Boolean;
begin
  Result := tfHasPalPixels in Flags;
end;

function TTileHelper.GetHasRGBPixels: Boolean;
begin
  Result := tfHasRGBPixels in Flags;
end;

function TTileHelper.GetHMirror_Initial: Boolean;
begin
  Result := tfHMirror_Initial in Flags;
end;

function TTileHelper.GetVMirror_Initial: Boolean;
begin
  Result := tfVMirror_Initial in Flags;
end;

procedure TTileHelper.SetActive(AValue: Boolean);
begin
  if AValue then
    Flags += [tfActive]
  else
    Flags -= [tfActive];
end;

procedure TTileHelper.SetHasPalPixels(AValue: Boolean);
begin
  if AValue then
    Flags += [tfHasPalPixels]
  else
    Flags -= [tfHasPalPixels];
end;

procedure TTileHelper.SetHasRGBPixels(AValue: Boolean);
begin
  if AValue then
    Flags += [tfHasRGBPixels]
  else
    Flags -= [tfHasRGBPixels];
end;

procedure TTileHelper.SetHMirror_Initial(AValue: Boolean);
begin
  if AValue then
    Flags += [tfHMirror_Initial]
  else
    Flags -= [tfHMirror_Initial];
end;

procedure TTileHelper.SetVMirror_Initial(AValue: Boolean);
begin
  if AValue then
    Flags += [tfVMirror_Initial]
  else
    Flags -= [tfVMirror_Initial];
end;

function TTileHelper.GetRGBPixelsPtr: PRGBPixels;
begin
  Assert(HasRGBPixels, 'TTileHelper !HasRGBPixels');
  Result := PRGBPixels(PByte(@Self) + SizeOf(TTile) + IfThen(HasPalPixels, SizeOf(TPalPixels)));
end;

function TTileHelper.GetPalPixelsPtr: PPalPixels;
begin
  Assert(HasPalPixels, 'TTileHelper !HasPalPixels');
  Result := PPalPixels(PByte(@Self) + SizeOf(TTile));
end;

function TTileHelper.GetRGBPixels(y, x: Integer): Integer;
begin
  Result := GetRGBPixelsPtr^[y, x];
end;

function TTileHelper.GetPalPixels(y, x: Integer): Byte;
begin
  Result := GetPalPixelsPtr^[y, x];
end;

procedure TTileHelper.SetRGBPixels(y, x: Integer; value: Integer);
begin
  GetRGBPixelsPtr^[y, x] := value;
end;

procedure TTileHelper.SetPalPixels(y, x: Integer; value: Byte);
begin
  GetPalPixelsPtr^[y, x] := value;
end;

class procedure TTileHelper.Defaults(var ATile: TTile);
begin
  ATile.PalIdx := -1;
  ATile.KFIndex := -1;
  ATile.Error := High(Cardinal);
end;

class function TTileHelper.Array1DNew(x: Integer; ARGBPixels, APalPixels: Boolean): PTileDynArray;
var
  i, size: Integer;
  data: PByte;
begin
  Result := nil;
  size := SizeOf(TTile) + IfThen(APalPixels, SizeOf(TPalPixels)) + IfThen(ARGBPixels, SizeOf(TRGBPixels));
  data := AllocMem(size * x);

  FillByte(data^, size * x, 0);
  SetLength(Result, x);

  for i := 0 to x - 1 do
  begin
    PTile(data)^.HasPalPixels := APalPixels;
    PTile(data)^.HasRGBPixels := ARGBPixels;
    Defaults(PTile(data)^);
    Result[i] := PTile(data);
    Inc(data, size);
  end;
end;

class procedure TTileHelper.Array1DDispose(var AArray: PTileDynArray);
var
  i: Integer;
  smallest: Pointer;
begin
  if Length(AArray) > 0 then
  begin
    // account for the array having been sorted
    smallest := AArray[0];
    for i := 1 to High(AArray) do
      if AArray[i] < smallest then
        smallest := AArray[i];

    if Assigned(smallest) then
      Freemem(smallest);
    SetLength(AArray, 0);
  end;
end;

class procedure TTileHelper.Array1DRealloc(var AArray: PTileDynArray; ANewX: integer);
var
  prevLen, i, size: Integer;
  data: PByte;
  smallest: PTile;
  HasPalPx, HasRGBPx: Boolean;
begin
  Assert(Length(AArray) > 0);

  // account for the array having been sorted
  smallest := AArray[0];
  for i := 1 to High(AArray) do
    if AArray[i] < smallest then
      smallest := AArray[i];

  prevLen := Length(AArray);
  HasPalPx := smallest^.HasPalPixels;
  HasRGBPx := smallest^.HasRGBPixels;

  size := SizeOf(TTile) + IfThen(HasPalPx, SizeOf(TPalPixels)) + IfThen(HasRGBPx, SizeOf(TRGBPixels));
  data := PByte(smallest);

  data := ReAllocMem(data, size * ANewX);
  SetLength(AArray, ANewX);

  // recompute existing array pointers
  for i := 0 to min(ANewX, prevLen) - 1 do
    AArray[i] := PTile(PByte(AArray[i]) + (data - PByte(smallest)));

  // init new pointers
  Inc(data, size * prevLen);
  for i := prevLen to ANewX - 1 do
  begin
    AArray[i] := PTile(data);
    FillChar(AArray[i]^, size, 0);
    AArray[i]^.HasPalPixels := HasPalPx;
    AArray[i]^.HasRGBPixels := HasRGBPx;
    Defaults(AArray[i]^);
    Inc(data, size);
  end;
end;

class function TTileHelper.New(ARGBPixels, APalPixels: Boolean): PTile;
begin
  Result := AllocMem(SizeOf(TTile) + IfThen(APalPixels, SizeOf(TPalPixels)) + IfThen(ARGBPixels, SizeOf(TRGBPixels)));
  FillByte(Result^, SizeOf(TTile), 0);

  Result^.HasPalPixels := APalPixels;
  Result^.HasRGBPixels := ARGBPixels;
  Defaults(Result^);

  if APalPixels then
    FillByte(Result^.GetPalPixelsPtr^[0, 0], sqr(cTileWidth), 0);

  if ARGBPixels then
    FillDWord(Result^.GetRGBPixelsPtr^[0, 0], sqr(cTileWidth), 0);
end;

class procedure TTileHelper.Dispose(var ATile: PTile);
begin
  FreeMemAndNil(ATile);
end;

procedure TTileHelper.CopyPalPixelsFrom(const ATile: TTile);
begin
  Move(ATile.GetPalPixelsPtr^[0, 0], GetPalPixelsPtr^[0, 0], SizeOf(TPalPixels));
end;

procedure TTileHelper.CopyPalPixels(const APalPixels: TPalPixels);
begin
  Move(APalPixels[0, 0], GetPalPixelsPtr^[0, 0], SizeOf(TPalPixels));
end;

procedure TTileHelper.CopyPalPixels(const APalPixels: TByteDynArray);
begin
  Move(APalPixels[0], GetPalPixelsPtr^[0, 0], SizeOf(TPalPixels));
end;

procedure TTileHelper.CopyRGBPixels(const ARGBPixels: TRGBPixels);
begin
  Move(ARGBPixels[0, 0], GetRGBPixelsPtr^[0, 0], SizeOf(TRGBPixels));
end;

procedure TTileHelper.CopyPalPixels(const AFrameBuffer: TByteDynArray2; AY, AX: Integer);
var
  ty: Integer;
begin
  for ty := 0 to cTileWidth - 1 do
  begin
    Move(AFrameBuffer[AY, AX], GetPalPixelsPtr^[ty, 0], cTileWidth * SizeOf(Byte));
    Inc(AY);
  end;
end;

procedure TTileHelper.BlitPalPixels(const AFrameBuffer: TByteDynArray2; AVMirror, AHMirror: Boolean; AY, AX: Integer);
var
  ty, tx, tym, txm: Integer;
begin
  for ty := 0 to cTileWidth - 1 do
  begin
    tym := ty;
    if AVMirror then tym := cTileWidth - 1 - tym;

    for tx := 0 to cTileWidth - 1 do
    begin
      txm := tx;
      if AHMirror then txm := cTileWidth - 1 - txm;

      AFrameBuffer[AY + ty, AX + tx] := PalPixels[tym, txm];
    end;
  end;
end;

procedure TTileHelper.ClearPalPixels;
begin
  FillByte(GetPalPixelsPtr^[0, 0], sqr(cTileWidth), 0);
end;

procedure TTileHelper.ClearRGBPixels;
begin
  FillDWord(GetRGBPixelsPtr^[0, 0], sqr(cTileWidth), 0);
end;

procedure TTileHelper.ClearPixels;
begin
  if HasPalPixels then ClearPalPixels;
  if HasRGBPixels then ClearRGBPixels;
end;

procedure TTileHelper.ExtractPalPixels(AArray: PFloat);
var
  i: Integer;
  PB: PByte;
  PF: PFloat;
begin
  Assert(HasPalPixels);
  PB := @GetPalPixelsPtr^[0, 0];
  PF := AArray;
  for i := 0 to Sqr(cTileWidth) - 1 do
  begin
    PF^ := PB^;
    Inc(PB);
    Inc(PF);
  end;
end;

procedure TTileHelper.LoadPalPixels(AArray: PFloat);
var
  i: Integer;
  PB: PByte;
  PF: PFloat;
begin
  Assert(HasPalPixels);
  PB := @GetPalPixelsPtr^[0, 0];
  PF := AArray;
  for i := 0 to Sqr(cTileWidth) - 1 do
  begin
    PB^ := Round(PF^);
    Inc(PB);
    Inc(PF);
  end;
end;

function TTileHelper.ComparePalPixelsTo(const ATile: TTile): Integer;
begin
  Result := CompareByte(GetPalPixelsPtr^[0, 0], ATile.GetPalPixelsPtr^[0, 0], sqr(cTileWidth));
end;

function TTileHelper.CompareRGBPixelsTo(const ATile: TTile): Integer;
begin
  Result := CompareDWord(GetRGBPixelsPtr^[0, 0], ATile.GetRGBPixelsPtr^[0, 0], sqr(cTileWidth));
end;

function TTileHelper.CompareRGBColorsTo(const ATile: TTile): Double;

  function DoOneComponent(APSelf, APOther: PByte): Integer;
  var
    ty: Integer;
  begin
    Result := 0;
    for ty := 0 to cTileWidth - 1 do
    begin
      // unroll by cTileWidth

      Result += Abs(APSelf[ 0] - APOther[ 0]);
      Result += Abs(APSelf[ 4] - APOther[ 4]);
      Result += Abs(APSelf[ 8] - APOther[ 8]);
      Result += Abs(APSelf[12] - APOther[12]);
      Result += Abs(APSelf[16] - APOther[16]);
      Result += Abs(APSelf[20] - APOther[20]);
      Result += Abs(APSelf[24] - APOther[24]);
      Result += Abs(APSelf[28] - APOther[28]);

      inc(APSelf, sizeof(Integer) * cTileWidth);
      inc(APOther, sizeof(Integer) * cTileWidth);
    end;
  end;

var
  PSelf, POther: PByte;
begin
  PSelf := PByte(GetRGBPixelsPtr);
  POther := PByte(ATile.GetRGBPixelsPtr);

  Result := DoOneComponent(@PSelf[0], @POther[0]);
  Result += DoOneComponent(@PSelf[1], @POther[1]);
  Result += DoOneComponent(@PSelf[2], @POther[2]);

  Result /= Sqr(cTileWidth) * cColorCpns;
end;

procedure TTileHelper.CopyFrom(const ATile: TTile);
begin
  UseCount := ATile.UseCount;
  TmpIndex := ATile.TmpIndex;
  PalIdx := ATile.PalIdx;
  Error := ATile.Error;
  MergeIndex := ATile.MergeIndex;
  KFIndex := ATile.KFIndex;
  Active := ATile.Active;
  HMirror_Initial := ATile.HMirror_Initial;
  VMirror_Initial := ATile.VMirror_Initial;

  if HasPalPixels and ATile.HasPalPixels then
    CopyPalPixels(ATile.GetPalPixelsPtr^);
  if HasRGBPixels and ATile.HasRGBPixels then
    CopyRGBPixels(ATile.GetRGBPixelsPtr^);
end;

{ TKeyFrame }

procedure TKeyFrame.DoPalettization;
var
  YakmoDSIdx: Integer;
  YakmoDataset: TDoubleDynArray2;

  procedure DoDCT(ATile: PTile);
  var
    dsIdx, ty, tx: Integer;
    CpnPixels: TCpnPixels;
  begin
    Assert(ATile^.Active);

    dsIdx := InterLockedIncrement(YakmoDSIdx);

    Encoder.ConvertToCpnPixels(ATile^, False, True, False, False, nil, CpnPixels);

    for ty := 0 to cTileWidth - 1 do
      for tx := 0 to cTileWidth - 1 do
        CpnPixels[0, ty, tx] *= 0.25;

    Encoder.ComputeCpnPixelsPsyVisFeaturesDouble(CpnPixels, Encoder.DitheringMode, cColorCpns, @YakmoDataset[dsIdx, 0]);
  end;

var
  DSLen, di, palIdx, iFrm, iFT, sy, sx: Integer;
  Frame: TFrame;
  TMI: PTileMapItem;
  Yakmo: PYakmo;
  YakmoClusters: TIntegerDynArray;
  PalIdxLUT: TIntegerDynArray;
begin
  DSLen := FrameCount * Encoder.FTileMapSize;

  // cluster by palette index

  SetLength(YakmoClusters, DSLen);

  if DSLen > Encoder.PaletteCountSetting then
  begin
    SetLength(YakmoDataset, DSLen, cTileDCTSize);

    YakmoDSIdx := -1;
    for iFrm := StartFrame to EndFrame do
    begin
      Frame := Encoder.FFrames[iFrm];

      Frame.AcquireFrameTiles;
      try
        for iFT := 0 to Encoder.FTileMapSize - 1 do
          DoDCT(Frame.FrameTiles[iFT]);
      finally
        Frame.ReleaseFrameTiles;
      end;
    end;
    Assert(YakmoDSIdx = DSLen - 1);

    Yakmo := yakmo_create(Encoder.PaletteCountSetting, 1, cYakmoMaxIterations, 1, 0, 0, 1);
    try
      yakmo_load_train_data(Yakmo, DSLen, cTileDCTSize, PPDouble(@YakmoDataset[0]));
      yakmo_train_on_data(Yakmo, @YakmoClusters[0]);
    finally
      yakmo_destroy(Yakmo);
    end;
  end
  else
  begin
    for di := 0 to DSLen - 1 do
      YakmoClusters[di] := di;
  end;

  // sort entire palettes by use count

  SetLength(Palettes, Encoder.PaletteCountSetting);
  SetLength(PalIdxLUT, Encoder.PaletteCountSetting);

  for palIdx := 0 to Encoder.PaletteCountSetting - 1 do
  begin
    Palettes[palIdx].UseCount := 0;
    Palettes[palIdx].PalIdx_Initial := palIdx;
  end;

  for di := 0 to High(YakmoClusters) do
    Inc(Palettes[YakmoClusters[di]].UseCount);

  QuickSort(Palettes[0], 0, Encoder.PaletteCountSetting - 1, SizeOf(Palettes[0]), @ComparePaletteUseCount);
  for palIdx := 0 to Encoder.PaletteCountSetting - 1 do
    PalIdxLUT[Palettes[palIdx].PalIdx_Initial] := palIdx;

  // assign final palette indexes

  YakmoDSIdx := -1;
  for iFrm := StartFrame to EndFrame do
  begin
    Frame := Encoder.FFrames[iFrm];
    for sy := 0 to Encoder.FTileMapHeight - 1 do
      for sx := 0 to Encoder.FTileMapWidth - 1 do
      begin
        Inc(YakmoDSIdx);
        TMI := @Frame.TileMap[sy, sx];

        TMI^.PalIdx := PalIdxLUT[YakmoClusters[YakmoDSIdx]];
      end;
  end;
  Assert(YakmoDSIdx = DSLen - 1);
end;

procedure TKeyFrame.BuildQuantizeDataset(APalIdx: Integer; var ADataset: TDoubleDynArray2; var AWeights: TCardinalDynArray);
const
  cFeatureCount = 3;
  cPosterizeBPC = 5;
var
  di, ty, tx, sy, sx, iFrm, iCol, DSLen, col: Integer;
  rr, gg, bb: Integer;
  Frame: TFrame;
  TMI: PTileMapItem;
  Tile: PTile;
  ColorsCnt: TCardinalDynArray;
begin
  SetLength(ColorsCnt, 1 shl (cBitsPerComp * cColorCpns));

  DSLen := 0;
  for iFrm := StartFrame to EndFrame do
  begin
    Frame := Encoder.FFrames[iFrm];

    Frame.AcquireFrameTiles;
    try
      for sy := 0 to Encoder.FTileMapHeight - 1 do
        for sx := 0 to Encoder.FTileMapWidth - 1 do
        begin
          TMI := @Frame.TileMap[sy, sx];

          if TMI^.PalIdx = APalIdx then
          begin
            Tile := Frame.FrameTiles[sy * Encoder.FTileMapWidth + sx];

            for ty := 0 to cTileWidth - 1 do
              for tx := 0 to cTileWidth - 1 do
              begin
                col := Tile^.RGBPixels[ty, tx];

                FromRGB(col, rr, gg, bb);
                rr := PosterizeBpc(rr, cPosterizeBPC);
                gg := PosterizeBpc(gg, cPosterizeBPC);
                bb := PosterizeBpc(bb, cPosterizeBPC);
                col := ToRGB(rr, gg, bb);

                if ColorsCnt[col] = 0 then
                  Inc(DSLen);
                Inc(ColorsCnt[col]);
              end;
          end;
        end;
    finally
      Frame.ReleaseFrameTiles;
    end;
  end;

  SetLength(ADataset, DSLen, cFeatureCount);
  SetLength(AWeights, DSLen);

  di := 0;
  for iCol := 0 to High(ColorsCnt) do
  begin
    if ColorsCnt[iCol] > 0 then
    begin
      FromRGB(iCol, rr, gg, bb);

      AWeights[di] := ColorsCnt[iCol];

      ADataset[di, 0] := rr;
      ADataset[di, 1] := gg;
      ADataset[di, 2] := bb;
      Inc(di);
    end;
  end;
  Assert(di = DSLen);
end;

procedure TKeyFrame.QuantizeUsingYakmo(const ADataset: TDoubleDynArray2; const AWeights: TCardinalDynArray; APalIdx,
  AColorCount: Integer);
const
  cFeatureCount = 3;
var
  iCol, DSLen: Integer;
  rr, gg, bb: Integer;
  Centroids: TDoubleDynArray2;
  Clusters: TIntegerDynArray;
  Yakmo: PYakmo;
  DetailedPal: TDetailedPalette;
  DetailedCol: PDetailedColor;
begin
  DetailedPal := Palettes[APalIdx].DetailedPalette;

  for iCol := 0 to DetailedPal.Count - 1 do
    Dispose(DetailedPal[iCol]);
  DetailedPal.Clear;

  DSLen := Length(ADataset);

  if DSLen <= 0 then
    Exit;

  SetLength(Clusters, DSLen);
  SetLength(Centroids, AColorCount, cFeatureCount);

  AColorCount := Min(AColorCount, DSLen);

  // use KMeans to quantize to AColorCount elements

  Yakmo := yakmo_create(AColorCount, 1, cYakmoMaxIterations, 1, 0, 0, 0);
  try
    yakmo_load_train_data_weighted(Yakmo, DSLen, cFeatureCount, PPDouble(@ADataset[0]), @AWeights[0]);
    yakmo_train_on_data(Yakmo, @Clusters[0]);
    yakmo_get_centroids(Yakmo, PPDouble(@Centroids[0]));
  finally
    yakmo_destroy(Yakmo);
  end;

  // retrieve palette data

  for iCol := 0 to AColorCount - 1 do
  begin
    New(DetailedCol);

    DetailedCol^.Active := not IsNan(Centroids[iCol, 0]) and not IsNan(Centroids[iCol, 1]) and not IsNan(Centroids[iCol, 2]);

    if DetailedCol^.Active then
    begin
      rr := EnsureRange(Round(Centroids[iCol, 0]), 0, cCompMaxValue);
      gg := EnsureRange(Round(Centroids[iCol, 1]), 0, cCompMaxValue);
      bb := EnsureRange(Round(Centroids[iCol, 2]), 0, cCompMaxValue);
      DetailedCol^.RGB := ToRGB(rr, gg, bb);
    end
    else
    begin
      DetailedCol^.RGB := cDitheringNullColor;
    end;

    FromRGB(DetailedCol^.RGB, rr, gg, bb);
    RGBToHSV(rr, gg, bb, DetailedCol^.Hue, DetailedCol^.Sat, DetailedCol^.Val);
    DetailedCol^.Luma := ToLuma(rr, gg, bb);
    DetailedPal.Add(DetailedCol);
  end;
end;

procedure TKeyFrame.QuantizePosterizerBased(APalIdx: Integer);
const
  cAddlColors : array[0..1] of Integer = ($ffffff, $000000);

  procedure PosterizePalette(DPal: TDetailedPalette);
  var
    iCol: Integer;
    ir, ig, ib, rr, gg, bb: Integer;
    l, a, b, lll, aaa, bbb, best, v: TFloat;
    DPItem: PDetailedColor;
  begin
    for iCol := 0 to DPal.Count - 1 do
    begin
      DPItem := DPal[iCol];

      FromRGB(DPItem^.RGB, rr, gg, bb);
      RGBToLAB(rr, gg, bb, l, a, b);

      best := Infinity;
      for ib := 0 to cMDCompMaxValue do
        for ig := 0 to cMDCompMaxValue do
          for ir := 0 to cMDCompMaxValue do
          begin
            rr := (ir * cCompMaxValue) div cMDCompMaxValue;
            gg := (ig * cCompMaxValue) div cMDCompMaxValue;
            bb := (ib * cCompMaxValue) div cMDCompMaxValue;

            RGBToLAB(rr, gg, bb, lll, aaa, bbb);

            v := DeltaE2000Sq(l, a, b, lll, aaa, bbb);

            if v < best then
            begin
              best := v;
              DPItem^.RGB := ToRGB(rr, gg, bb);
            end;
          end;

      FromRGB(DPItem^.RGB, rr, gg, bb);
      RGBToHSV(rr, gg, bb, DPItem^.Hue, DPItem^.Sat, DPItem^.Val);
      DPItem^.Luma := ToLuma(rr, gg, bb);
    end;
  end;

  function HasColor(DPal: TDetailedPalette; AColor: Integer): Boolean;
  var i: Integer;
  begin
    Result := False;
    for i := 0 to DPal.Count - 1 do
      if DPal[i]^.RGB = AColor then
        Exit(True);
  end;

var
  i, j, prevCol, col, uniqueColCount, pbColCount, bestUniqueColCount, bestPbColCount: Integer;
  rr, gg, bb: Byte;
  DPItem: PDetailedColor;
  DPal: TDetailedPalette;
  Dataset: TDoubleDynArray2;
  Weights: TCardinalDynArray;
begin
  bestUniqueColCount := -1;
  bestPbColCount := -1;
  pbColCount := Encoder.FPaletteSize;

  DPal := Palettes[APalIdx].DetailedPalette;

  // build a ADataset of RGB pixels

  BuildQuantizeDataset(APalIdx, Dataset, Weights);

  repeat
    // call appropriate method

    QuantizeUsingYakmo(Dataset, Weights, APalIdx, pbColCount);

    // posterize palette

    PosterizePalette(DPal);

    // count unique colors

    DPal.Sort(@CompareDetailedColorYSH);
    uniqueColCount := DPal.Count;
    prevCol := -1;
    for i := 0 to DPal.Count - 1 do
    begin
      DPItem := DPal[i];
      col := DPItem^.RGB;
      if col = prevCol then
        Dec(uniqueColCount);
      prevCol := col;
    end;

    if (uniqueColCount >= bestUniqueColCount) and (uniqueColCount <= Encoder.FPaletteSize) then
    begin
      bestUniqueColCount := uniqueColCount;
      bestPbColCount := pbColCount;
    end;

    // clear palette

    for i := 0 to DPal.Count - 1 do
      Dispose(DPal[i]);
    DPal.Clear;

    Inc(pbColCount);

  until (uniqueColCount >= Encoder.FPaletteSize) or (pbColCount >= Encoder.FPaletteSize shl 2);

  Assert(bestUniqueColCount <= Encoder.FPaletteSize);

  // call appropriate method

  QuantizeUsingYakmo(Dataset, Weights, APalIdx, bestPbColCount);

  // posterize palette

  PosterizePalette(DPal);

  // prune duplicate colors

  DPal.Sort(@CompareDetailedColorYSH);
  prevCol := -1;
  for i := 0 to DPal.Count - 1 do
  begin
    DPItem := DPal[i];
    col := DPItem^.RGB;
    if col = prevCol then
    begin
      Dispose(DPal[i]);
      DPal[i] := nil;
    end;
    prevCol := col;
  end;
  DPal.Pack;
  Assert(DPal.Count = bestUniqueColCount);

  // ensure enough colors (stuff with commmon colors)

  j := 0;
  for i := DPal.Count to Encoder.FPaletteSize - 1 do
  begin
    New(DPItem);
    DPItem^.Active := True;

    while HasColor(DPal, cAddlColors[j]) and (j < High(cAddlColors)) do
      Inc(j);

    DPItem^.RGB := cAddlColors[j];
    FromRGB(DPItem^.RGB, rr, gg, bb);
    RGBToHSV(rr, gg, bb, DPItem^.Hue, DPItem^.Sat, DPItem^.Val);
    DPItem^.Luma := ToLuma(rr, gg, bb);

    DPal.Add(DPItem);
  end;
end;

procedure TKeyFrame.DoQuantization(APalIdx: Integer);
var
  DetailedPal: TDetailedPalette;
  col: Integer;
  colIdx: Integer;
begin
  DetailedPal := TDetailedPalette.Create;
  Palettes[APalIdx].DetailedPalette := DetailedPal;
  try
    // do quantize

    QuantizePosterizerBased(APalIdx);

    // split most used colors into tile palettes

    DetailedPal.Sort(@CompareDetailedColorYSH);

    SetLength(Palettes[APalIdx].PaletteRGB, DetailedPal.Count);

    for colIdx := 0 to DetailedPal.Count - 1 do
    begin
      col := DetailedPal[colIdx]^.RGB;

      Palettes[APalIdx].PaletteRGB[colIdx] := col;

      Dispose(DetailedPal[colIdx]);
    end;

  finally
    DetailedPal.Free;
    Palettes[APalIdx].DetailedPalette := nil;
  end;
end;

procedure TKeyFrame.MakeShadowPalettes;
var
  palIdx, colIdx: Integer;
  rr, gg, bb, col: Integer;
begin
  SetLength(Palettes, Encoder.PaletteCountSetting shl 1);

  for palIdx := Encoder.PaletteCountSetting to High(Palettes) do
  begin
    SetLength(Palettes[palIdx].PaletteRGB, Length(Palettes[palIdx - Encoder.PaletteCountSetting].PaletteRGB));

    for colIdx := 0 to High(Palettes[palIdx].PaletteRGB) do
    begin
      col := Palettes[palIdx - Encoder.PaletteCountSetting].PaletteRGB[colIdx];

      if col <> cDitheringNullColor then
      begin
        FromRGB(col, rr, gg, bb);

        rr := rr * cMDShadowLevel div cCompMaxValue;
        gg := gg * cMDShadowLevel div cCompMaxValue;
        bb := bb * cMDShadowLevel div cCompMaxValue;

        Palettes[palIdx].PaletteRGB[colIdx] := ToRGB(rr, gg, bb);
      end
      else
      begin
        Palettes[palIdx].PaletteRGB[colIdx] := col;
      end;
    end;
  end;
end;

procedure TKeyFrame.LogPSNR;
var
  kfIdx: Integer;
  psnrCml: Double;
begin
  InterLockedDecrement(ReconstructFramesLeft);
  if ReconstructFramesLeft <= 0 then
  begin
    ReconstructPSNR := ReconstructPSNRCml / (Encoder.FTileMapSize * FrameCount);
    WriteLn('KF: ', StartFrame:8, ' PSNR-HVS: ', ReconstructPSNR:12:6, ' (by tile)');

    InterLockedDecrement(Encoder.FKeyFramesLeft);
    if Encoder.FKeyFramesLeft <= 0 then
    begin
      psnrCml := 0;
      for kfIdx := 0 to High(Encoder.FKeyFrames) do
        psnrCml += Encoder.FKeyFrames[kfIdx].ReconstructPSNRCml;

      Encoder.FReconstructPSNR := psnrCml / (Encoder.FTileMapSize * Length(Encoder.FFrames));
      WriteLn('All:', Length(Encoder.FFrames):8, ' PSNR-HVS: ', Encoder.FReconstructPSNR:12:6, ' (by tile)');
    end;
  end;
end;

constructor TKeyFrame.Create(AParent: TTilingEncoder; AIndex, AStartFrame, AEndFrame: Integer);
begin
  Encoder := AParent;
  Index := AIndex;
  StartFrame := AStartFrame;
  EndFrame := AEndFrame;
  FrameCount := AEndFrame - AStartFrame + 1;

  SpinLeave(@ReconstructLock);
end;

destructor TKeyFrame.Destroy;
begin
  inherited Destroy;
end;

{ TFrameBuffer }

constructor TFrameBuffer.Create(ABufferCount, AHeight, AWidth: Integer);
begin
  SetLength(FrameBuffer, ABufferCount, AHeight, AWidth);
end;

function TFrameBuffer.GetBuffer(ARelativeIndex: Integer): TByteDynArray2;
begin
  Result := FrameBuffer[(CurBufferIndex + ARelativeIndex + Length(FrameBuffer)) mod Length(FrameBuffer)];
end;

function TFrameBuffer.GetBuffer: TByteDynArray2;
begin
  Result := FrameBuffer[CurBufferIndex];
end;

procedure TFrameBuffer.AdvanceFrame;
begin
  CurBufferIndex := (CurBufferIndex + 1) mod Length(FrameBuffer);
end;

{ TDCTBuffer }

constructor TDCTBuffer.Create(ABufferCount, APaletteCount, ASize: Integer);
begin
  SetLength(DCTBuffer, ABufferCount, APaletteCount, ASize);
end;

function TDCTBuffer.GetBuffer(ARelativeIndex: Integer): TDCTDynArray2;
begin
  Result := DCTBuffer[(CurBufferIndex + ARelativeIndex + Length(DCTBuffer)) mod Length(DCTBuffer)];
end;

function TDCTBuffer.GetBuffer: TDCTDynArray2;
begin
  Result := DCTBuffer[CurBufferIndex];
end;

procedure TDCTBuffer.AdvanceFrame;
begin
  CurBufferIndex := (CurBufferIndex + 1) mod Length(DCTBuffer);
end;

{ TFrame }

constructor TFrame.Create(AParent: TTilingEncoder; AIndex: Integer);
var
  sy, sx: Integer;
begin
  Encoder := AParent;
  Index := AIndex;

  FrameTilesEvent := CreateEvent(nil, True, False, nil);
  CompressedFrameTiles := TMemoryStream.Create;
  InterframeCorrelationEvent := CreateEvent(nil, True, False, nil);
  LoadFromImageFinishedEvent := CreateEvent(nil, True, False, nil);
  SpinLeave(@FrameTilesLock);

  SetLength(TileMap, Encoder.FTileMapHeight, Encoder.FTileMapWidth);
  for sy := 0 to Encoder.FTileMapHeight - 1 do
    for sx := 0 to Encoder.FTileMapWidth - 1 do
      TileMap[sy, sx].Reset(False, False);
end;

destructor TFrame.Destroy;
begin
  CloseHandle(LoadFromImageFinishedEvent);
  CloseHandle(InterframeCorrelationEvent);
  CompressedFrameTiles.Free;
  CloseHandle(FrameTilesEvent);

  if Assigned(IntraReducedTiles) then
    TTile.Array1DDispose(IntraReducedTiles);

  inherited Destroy;
end;

procedure TFrame.CompressFrameTiles;
var
  CompStream: Tcompressionstream;
begin
  CompressedFrameTiles.Clear;
  CompStream := Tcompressionstream.create(Tcompressionlevel.cldefault, CompressedFrameTiles, True);
  try
    CompStream.WriteBuffer(FrameTiles[0]^, Length(TileMap) * Length(TileMap[0]) * CFrameTileSize);
    CompStream.flush;
  finally
    CompStream.Free;
  end;

  Assert(CompressedFrameTiles.Size > 0);

  // now that FrameTiles are compressed, dispose them

  TTile.Array1DDispose(FrameTiles);
end;

procedure TFrame.AcquireFrameTiles;
var
  CompStream: Tdecompressionstream;
  ftrc: Integer;
begin
  SpinEnter(@FrameTilesLock);
  try
    Inc(FrameTilesRefCount);
    ftrc := FrameTilesRefCount;
  finally
    SpinLeave(@FrameTilesLock);
  end;

  if ftrc = 1 then
  begin
    Assert(CompressedFrameTiles.Size > 0);

    CompressedFrameTiles.Position := 0;
    FrameTiles := TTile.Array1DNew(Length(TileMap) * Length(TileMap[0]), CFrameTilesHaveRGBPixels, CFrameTilesHavePalPixels);

    CompStream := Tdecompressionstream.create(CompressedFrameTiles, True);
    try
      CompStream.ReadBuffer(FrameTiles[0]^, Length(TileMap) * Length(TileMap[0]) * CFrameTileSize);
    finally
      CompStream.Free;
    end;

    // signal other threads decompression is done
    SetEvent(FrameTilesEvent);
  end
  else
  begin
    WaitForSingleObject(FrameTilesEvent, INFINITE);
  end;
end;

procedure TFrame.ReleaseFrameTiles;
begin
  SpinEnter(@FrameTilesLock);
  try
    Dec(FrameTilesRefCount);
    if FrameTilesRefCount <= 0 then
    begin
      Assert(FrameTilesRefCount = 0);
      TTile.Array1DDispose(FrameTiles);

      ResetEvent(FrameTilesEvent);
    end;
  finally
    SpinLeave(@FrameTilesLock);
  end;
end;

function TFrame.GetUsedTileCount: Integer;
var
  Used: TByteDynArray;
  sx, sy: Integer;
  TMI: PTileMapItem;
begin
  Result := 0;

  if Length(Encoder.Tiles) = 0 then
    Exit;

  SetLength(Used, Length(Encoder.Tiles));
  FillByte(Used[0], Length(Encoder.Tiles), 0);

  for sy := 0 to Encoder.FTileMapHeight - 1 do
    for sx := 0 to Encoder.FTileMapWidth - 1 do
    begin
      TMI := @TileMap[sy, sx];

      if TMI^.TileIdx >= 0 then
        Used[TMI^.TileIdx] := 1;
    end;

  for sx := 0 to High(Used) do
    Inc(Result, Used[sx]);
end;

procedure TFrame.ResetTileMap(AKeepPalIdxs, AKeepMirrors: Boolean);
var
  sy, sx: Integer;
begin
  for sy := 0 to Encoder.FTileMapHeight - 1 do
    for sx := 0 to Encoder.FTileMapWidth - 1 do
      TileMap[sy,sx].Reset(AKeepPalIdxs, AKeepMirrors);
end;

function TFrame.GetUnpredictedTileCount: Integer;
var
  sy, sx: Integer;
  TMI: PTileMapItem;
begin
  Result := 0;
  for sy := 0 to Encoder.FTileMapHeight - 1 do
    for sx := 0 to Encoder.FTileMapWidth - 1 do
    begin
      TMI := @TileMap[sy, sx];

      if not TMI^.IsPredicted then
        Inc(Result);
    end;
end;

procedure TFrame.GetPredictExtents(ARadius, ADY, ADX: Integer; out oxmn, oxmx, oymn, oymx: Integer);
begin
  oymn := Max(0, ADY - ARadius - 1);
  oymx := Min(Encoder.FScreenHeight - cTileWidth, ADY + ARadius);
  oxmn := Max(0, ADX - ARadius - 1);
  oxmx := Min(Encoder.FScreenWidth - cTileWidth, ADX + ARadius);
end;

procedure TFrame.PrepareDCTs(AMTPool: TMTPool; const ADCTs: TDCTDynArray2; const ABuffer: TByteDynArray2);

  procedure DoDCTs(AIndex: PtrInt; AData: Pointer);
  var
    iPal, x, yx: Integer;
    DCTTile: PTile;
    CpnPixels: TCpnPixels;
  begin
    DCTTile := TTile.New(False, True);
    try
      yx := AIndex * (Encoder.FScreenWidth - cTileWidth + 1);

      for x := 0 to Encoder.FScreenWidth - cTileWidth do
      begin
        DCTTile^.CopyPalPixels(ABuffer, AIndex, x);

        for iPal := 0 to High(PKeyFrame.Palettes) do
        begin
          Encoder.ConvertToCpnPixels(DCTTile^, True, False, False, False, PKeyFrame.Palettes[iPal].PaletteRGB, CpnPixels);
          Encoder.ComputeCpnPixelsPsyVisFeatures(CpnPixels, pvsPSNRHVS, cColorCpns, @ADCTs[iPal, yx, 0]);
        end;

        Inc(yx);
      end;
    finally
      TTile.Dispose(DCTTile);
    end;
  end;

begin
  AMTPool.DoLocalProc(@DoDCTs, 0, Encoder.FScreenHeight - cTileWidth);
end;

procedure TFrame.PredictTileMotion(ARadius, ABackBufferOffset, ADY, ADX: Integer; ATMI: PTileMapItem; const ADCT: TDCT;
  const ADCTs: TDCTDynArray2; const APenaltyLUT: TCardinalDynArray);
var
  iPal, oy, yx, penLutXOff, penLutYOff, penLutW: Integer;
  state: TDCTCribbleState;
  PrevDCTPtr: PDCTScalar;
begin
  state.Error := High(Cardinal);
  state.Y := MaxInt;
  state.X := MaxInt;
  state.DY := ADY;
  state.DX := ADX;
  state.PalIdx := ATMI^.PalIdx;

  GetPredictExtents(ARadius, state.DY, state.DX, state.oxmn, state.oxmx, state.oymn, state.oymx);

  penLutXOff := ARadius + 1;
  penLutYOff := ARadius + 1;
  penLutW := penLutXOff shl 1;
  for iPal := 0 to High(PKeyFrame.Palettes) do
  begin
    state.PenaltyLUT := @APenaltyLUT[(penLutYOff + (state.oymn - ADY)) * penLutW + penLutXOff];

    for oy := state.oymn to state.oymx do
    begin
      yx := oy * (Encoder.FScreenWidth - cTileWidth + 1) + state.oxmn;
      PrevDCTPtr := @ADCTs[iPal, yx, 0];

      CribbleEuclideanDCTPtr(@ADCT[0], PrevDCTPtr, @state, oy, iPal);

      Inc(state.PenaltyLUT, penLutW);
    end;
  end;

  if state.Error <= ATMI^.Error then
  begin
    ATMI^.IsPredicted := True;
    ATMI^.TileIdx := -1;
    ATMI^.PalIdx := state.PalIdx;
    ATMI^.Error := state.Error;
    ATMI^.MotionY := state.Y - ADY;
    ATMI^.MotionX := state.X - ADX;
    ATMI^.MotionBackBufferOffset := ABackBufferOffset;
  end;
end;

procedure TFrame.PredictTileIntra(ADY, ADX: Integer; ATMI: PTileMapItem; const ADCT: TDCT; const ADCTs: TDCTDynArray2);
var
  iPal, oy, ox, oymn, oymx, oxmn, oxmx, yx, bestPal, bestX, bestY: Integer;
  bestErr: Cardinal;
  err: Cardinal;
  PrevDCTPtr: PDCTScalar;
begin
  GetPredictExtents(High(ShortInt), ADY, ADX, oxmn, oxmx, oymn, oymx);

  bestPal := -1;
  bestErr := High(Cardinal);
  bestY := MaxInt;
  bestX := MaxInt;

  for iPal := 0 to High(PKeyFrame.Palettes) do
    for oy := oymn to oymx do
    begin
      if InRange(oy - ADY, -cTileWidth, cTileWidth - 1) then
        Continue;

      yx := oy * (Encoder.FScreenWidth - cTileWidth + 1) + oxmn;
      for ox := oxmn to oxmx do
      begin
        if not InRange(ox - ADX, -cTileWidth, cTileWidth - 1) then
        begin
          PrevDCTPtr := @ADCTs[iPal, yx, 0];

          err := CompareEuclideanDCTPtr_asm(@ADCT[0], PrevDCTPtr);

          if err < bestErr then
          begin
            bestErr := err;
            bestY := oy;
            bestX := ox;
            bestPal := iPal;
          end;
        end;

        Inc(yx);
      end;
    end;

  ATMI^.IsPredicted := True;
  ATMI^.TileIdx := -1;
  ATMI^.PalIdx := bestPal;
  ATMI^.Error := bestErr;
  ATMI^.MotionY := bestY - ADY;
  ATMI^.MotionX := bestX - ADX;
end;

procedure TFrame.Predict(AMTPool: TMTPool; ARadius, ABackBufferOffset: Integer; ADCTBuffer: TDCTBuffer; AFrameBuffer: TFrameBuffer);
var
  PenaltyLUT: TCardinalDynArray;

  procedure DoXY(AIndex: PtrInt; AData: Pointer);
  var
    dx, dy, sy, sx: Integer;
    iIsPal: Boolean;
    TMI: PTileMapItem;
    FrameTile: PTile;
    CurCpnPixels: TCpnPixels;
    CurDCT: TDCT;
  begin
    DivMod(AIndex, Encoder.FTileMapWidth, sy, sx);

    TMI := @TileMap[sy, sx];
    FrameTile := FrameTiles[AIndex];

    dx := sx shl cTileWidthBits;
    dy := sy shl cTileWidthBits;

    for iIsPal := False to True do
    begin
      Encoder.ConvertToCpnPixels(FrameTile^, iIsPal, False, FrameTile^.VMirror_Initial, FrameTile^.HMirror_Initial, PKeyFrame.Palettes[FrameTile^.PalIdx].PaletteRGB, CurCpnPixels);
      Encoder.ComputeCpnPixelsPsyVisFeatures(CurCpnPixels, pvsPSNRHVS, cColorCpns, @CurDCT[0]);

      if ABackBufferOffset = 0 then
      begin
        PredictTileIntra(dy, dx, TMI, CurDCT, ADCTBuffer.GetBuffer)
      end
      else
      begin
        PredictTileMotion(ARadius, ABackBufferOffset, dy, dx, TMI, CurDCT, ADCTBuffer.GetBuffer(-ABackBufferOffset), PenaltyLUT);
      end;
    end;
  end;

var
  x, y, penLutXOff, penLutYOff, penLutW, penLutH: Integer;
  pPenalty: PCardinal;
begin
  Assert(ARadius >= 0);
  Assert(ABackBufferOffset >= 0);

  if ARadius = 0 then
    Exit;

  Dec(ARadius);

  penLutXOff := ARadius + 1;
  penLutYOff := ARadius + 1;
  penLutW := penLutXOff shl 1;
  penLutH := penLutYOff shl 1;
  SetLength(PenaltyLUT, penLutW * penLutH);
  pPenalty := @PenaltyLUT[0];
  for y := 0 to penLutH - 1 do
    for x := 0 to penLutW - 1 do
    begin
      pPenalty^ := ApplyMotionPredictionPenalty(x, y, penLutXOff, penLutYOff, ABackBufferOffset);
      Inc(pPenalty);
    end;

  AMTPool.DoLocalProc(@DoXY, 0, Encoder.FTileMapSize - 1);
end;

procedure DoAsyncLoadFromImage(AData : Pointer);
var
  Frame: TFrame;
begin
  Frame := TFrame(AData);

  Frame.AsyncLoadFromImage;
end;

procedure TFrame.LoadFromImage(AImageWidth, AImageHeight: Integer; AImage: PInteger);
var
  i, j, sx, sy, col, ti, tx, ty: Integer;
  pcol: PInteger;
begin
  // create frame tiles from image data

  FrameTiles := TTile.Array1DNew(Encoder.FTileMapSize, CFrameTilesHaveRGBPixels, CFrameTilesHavePalPixels);

  pcol := PInteger(AImage);
  for j := 0 to AImageHeight - 1 do
  begin
    sy := j + (Encoder.ScreenHeight - AImageHeight) div 2;

    for i := 0 to AImageWidth - 1 do
      begin
        col := pcol^;
        Inc(pcol);

        sx := i + (Encoder.ScreenWidth - AImageWidth) div 2;

        if (sx >= 0) and (sy >= 0) and (sy < Encoder.FScreenHeight) and (sx < Encoder.FScreenWidth) then
        begin
          ti := Encoder.FTileMapWidth * (sy shr cTileWidthBits) + (sx shr cTileWidthBits);
          tx := sx and (cTileWidth - 1);
          ty := sy and (cTileWidth - 1);
          col := SwapRB(col);

          FrameTiles[ti]^.RGBPixels[ty, tx] := col;
        end;
      end;
  end;

  // moderate the number of threads
  if Index >= Encoder.MaxThreadCount then
    WaitForSingleObject(Encoder.FFrames[Index - Encoder.MaxThreadCount].LoadFromImageFinishedEvent, INFINITE);

  TThread.ExecuteInThread(@DoAsyncLoadFromImage, Self);
end;

procedure TFrame.PredictedBlit(AMTPool: TMTPool; AFrameBuffer: TFrameBuffer);

  procedure DoBlit(AIndex: PtrInt; AData: Pointer);
  var
    sy, sx, dx, dy, ty: Integer;
    psnrCml: Double;
    TMI: PTileMapItem;
    FrontBuf, BackBuf: TByteDynArray2;
  begin
    psnrCml := 0;

    sy := AIndex;
    dy := sy shl cTileWidthBits;

    FrontBuf := AFrameBuffer.GetBuffer;

    for sx := 0 to Encoder.FTileMapWidth - 1 do
    begin
      dx := sx shl cTileWidthBits;

      TMI := @TileMap[sy, sx];

      if TMI^.IsPredicted then
      begin
        // draw fb (motion predicted tile)

        BackBuf := AFrameBuffer.GetBuffer(-TMI^.MotionBackBufferOffset);
        for ty := 0 to cTileWidth - 1 do
        begin
          Move(BackBuf[dy + TMI^.MotionY, dx + TMI^.MotionX], FrontBuf[dy, dx], cTileWidth * SizeOf(Byte));
          Inc(dy);
        end;
        Dec(dy, cTileWidth);
      end
      else
      begin
        // draw fb (pal tile)

        Encoder.FTiles[TMI^.TileIdx]^.BlitPalPixels(FrontBuf, TMI^.VMirror, TMI^.HMirror, dy, dx);
      end;

      psnrCml += EuclideanToPSNR(TMI^.Error);
    end;

    SpinEnter(@PKeyFrame.ReconstructLock);
    PKeyFrame.ReconstructPSNRCml += psnrCml;
    SpinLeave(@PKeyFrame.ReconstructLock);
  end;

begin
  AMTPool.DoLocalProc(@DoBlit, 0, Encoder.FTileMapHeight - 1);
end;

procedure TFrame.DirectBlit(AMTPool: TMTPool; const ABuffer: TByteDynArray2);

  procedure DoBlit(AIndex: PtrInt; AData: Pointer);
  var
    dx, dy, sx, yx: Integer;
    FrameTile: PTile;
  begin
    dy := AIndex shl cTileWidthBits;
    yx := AIndex * Encoder.FTileMapWidth;

    for sx := 0 to Encoder.FTileMapWidth - 1 do
    begin
      dx := sx shl cTileWidthBits;

      FrameTile := FrameTiles[yx];
      FrameTile^.BlitPalPixels(ABuffer, FrameTile^.VMirror_Initial, FrameTile^.HMirror_Initial, dy, dx);

      Inc(yx);
    end;
  end;

begin
  AMTPool.DoLocalProc(@DoBlit, 0, Encoder.FTileMapHeight - 1);
end;

function TFrame.PrepareInterFrameData: TFloatDynArray2;
var
  py, px, pxm, sz, di, col, width: Integer;
  rr, gg, bb: Integer;
  FT: PTile;
begin
  Result := nil;
  sz := Encoder.FTileMapSize * Sqr(cTileWidth);
  width := Encoder.FTileMapWidth * cTileWidth;

  SetLength(Result, cColorCpns, sz);

  di := 0;
  for py := 0 to Encoder.FTileMapHeight * cTileWidth - 1 do
    for px := 0 to width - 1 do
    begin
      pxm := IfThen(Odd(py), width - 1 - px, px);

      FT := FrameTiles[(py shr cTileWidthBits) * Encoder.FTileMapWidth + (pxm shr cTileWidthBits)];
      col := FT^.RGBPixels[py and (cTileWidth - 1), pxm and (cTileWidth - 1)];

      FromRGB(col, rr, gg, bb);
      RGBToLAB(rr, gg, bb, Result[0, di], Result[1, di], Result[2, di]);

      Inc(di);
    end;
  Assert(di = sz);
end;

procedure TFrame.AsyncLoadFromImage;
var
  iDCT, iLAB, yx: Integer;
  errAcc: Cardinal;
  HMirror, VMirror: Boolean;
  Tile: PTile;
  TMI: PTileMapItem;
  prevFrameICD: TFloatDynArray2;
  CpnPixels: TCpnPixels;
  PlainDCT: TDCT;
begin
  // compute inter-frame correlations

  InterframeCorrelationData := PrepareInterFrameData;
  SetEvent(InterframeCorrelationEvent);

  if Index > 0 then
  begin
    // wait prev frame InterframeCorrelationData
    WaitForSingleObject(Encoder.FFrames[Index - 1].InterframeCorrelationEvent, INFINITE);

    prevFrameICD := Encoder.FFrames[Index - 1].InterframeCorrelationData;

    InterframeCorrelation := -Infinity;
    for iLAB := 0 to High(InterframeCorrelationData) do
      InterframeCorrelation := Max(InterframeCorrelation, Encoder.PearsonCorrelation(prevFrameICD[iLAB], InterframeCorrelationData[iLAB]));
  end;

  // also handle tilemap H/V mirrors

  SetLength(PSNRPenalties, Encoder.FTileMapSize);
  for yx := 0 to Encoder.FTileMapSize - 1 do
  begin
    Tile := FrameTiles[yx];
    TMI := @TileMap[yx div Encoder.FTileMapWidth, yx mod Encoder.FTileMapWidth];

    Encoder.GetTileHVMirrorHeuristics(Tile^, False, HMirror, VMirror);

    Tile^.Active := True;
    Tile^.UseCount := 1;
    Tile^.TmpIndex := -1;
    Tile^.HMirror_Initial := HMirror;
    Tile^.VMirror_Initial := VMirror;

    TMI^.HMirror := HMirror;
    TMI^.VMirror := VMirror;

    if HMirror then Encoder.HMirrorTile(Tile^);
    if VMirror then Encoder.VMirrorTile(Tile^);

    Encoder.ConvertToCpnPixels(Tile^, False, False, False, False, nil, CpnPixels);
    Encoder.ComputeCpnPixelsPsyVisFeatures(CpnPixels, pvsDCT, cColorCpns, @PlainDCT[0]);

    errAcc := 0;
    for iDCT := cTileDCTUndispersedCount to cTileDCTSize - 1 do
      errAcc += Sqr(PlainDCT[iDCT]);
    PSNRPenalties[yx] := Sqrt(Max(0, EuclideanToPSNR(errAcc)));
  end;

  // compress frame tiles to save memory

  CompressFrameTiles;

  Write(Index + 1:8, ' / ', Length(Encoder.FFrames):8, #13);

  // done

  SetEvent(LoadFromImageFinishedEvent);

  // wait until the next frame has finished to free InterframeCorrelationData

  if Index < High(Encoder.FFrames) then
    WaitForSingleObject(Encoder.FFrames[Index + 1].LoadFromImageFinishedEvent, INFINITE);
  SetLength(InterframeCorrelationData, 0);
end;

procedure TFrame.Reconstruct(AMTPool: TMTPool);
var
  DS: PTilingDataset;

  procedure DoXY(AIndex: PtrInt; AData: Pointer);
  var
    sx, sy, dsIdx: Integer;
    err: Cardinal;
    HMirrror, VMirrror, iIsPal: Boolean;

    FrameTile: PTile;
    TMI: PTileMapItem;

    FTDCT: TDCT;
    CpnPixels: TCpnPixels;
  begin
    DivMod(AIndex, Encoder.FTileMapWidth, sy, sx);

    TMI := @TileMap[sy, sx];

    FrameTile := FrameTiles[AIndex];

    for VMirrror := False to True do
      for HMirrror := False to True do
        for iIsPal := False to True do
        begin
          Encoder.ConvertToCpnPixels(FrameTile^, iIsPal, False, FrameTile^.VMirror_Initial xor VMirrror, FrameTile^.HMirror_Initial xor HMirrror, PKeyFrame.Palettes[FrameTile^.PalIdx].PaletteRGB, CpnPixels);
          Encoder.ComputeCpnPixelsPsyVisFeatures(CpnPixels, pvsPSNRHVS, cColorCpns, @FTDCT[0]);

          dsIdx := ann_kdtree_short_search(DS^.ANN, @FTDCT[0], 0, @err);

          if InRange(dsIdx, 0, DS^.KNNSize - 1) and (err <= TMI^.Error) then
          begin
      	    TMI^.TileIdx := dsIdx div Encoder.PaletteCount;
      	    TMI^.PalIdx := dsIdx mod Encoder.PaletteCount;
      	    TMI^.VMirror := VMirrror;
      	    TMI^.HMirror := HMirrror;
      	    TMI^.Error := err;
      	    TMI^.IsPredicted := False;
          end;
        end;
  end;

begin
  DS := Encoder.FTilingDataset;
  if DS^.KNNSize <= 0 then
    Exit;

  AMTPool.DoLocalProc(@DoXY, 0, Encoder.FTileMapSize - 1);
end;

procedure TFrame.IntraReduce(ATargetTileCount: Integer);
var
  YakmoDataset: TDoubleDynArray2;

  procedure DoDCT(AIndex: PtrInt; AData: Pointer);
  var
    Tile: PTile;
  begin
    Tile := FrameTiles[AIndex];
    Assert(Tile^.Active);

    Encoder.ComputePalTilePsyVisFeatures(PByte(Tile^.GetPalPixelsPtr), @YakmoDataset[AIndex, 0]);
  end;

var
  nbTiles, DSLen, sy, sx, iDS, iCluster, iDCT, bestIdx: Integer;
  best, d: Double;

  Tile: PTile;
  TMI: PTileMapItem;
  Yakmo: PYakmo;

  DCTDouble: array[0 .. TParallelMiniBatchKMeans.CDCTVectorSize - 1] of Double;
  YakmoCentroids: TDoubleDynArray2;
  YakmoClusters: TIntegerDynArray;
begin
  AcquireFrameTiles;
  try
    DSLen := Encoder.FTileMapSize;

    // compute frame tiles DCT

    SetLength(YakmoDataset, DSLen, TParallelMiniBatchKMeans.CDCTVectorSize);
    TMTPool.DoStandaloneLocalProc(@DoDCT, 0, DSLen - 1, Encoder.MaxThreadCount);

    // reduce to TileCount tiles (use Yakmo KMeans)

    DSLen := Length(YakmoDataset);
    nbTiles := min(ATargetTileCount, DSLen);
    SetLength(YakmoClusters, DSLen);
    SetLength(YakmoCentroids, nbTiles, TParallelMiniBatchKMeans.CDCTVectorSize);

    Yakmo := yakmo_create(nbTiles, 1, cYakmoMaxIterations, 1, 0, 0, 1);
    try
      yakmo_set_num_threads(Encoder.MaxThreadCount);

      yakmo_load_train_data(Yakmo, Length(YakmoDataset), TParallelMiniBatchKMeans.CDCTVectorSize, PPDouble(@YakmoDataset[0]));
      yakmo_train_on_data(Yakmo, @YakmoClusters[0]);
      yakmo_get_centroids(Yakmo, PPDouble(@YakmoCentroids[0]));
    finally
      yakmo_destroy(Yakmo);
    end;

    // store centroid tiles

    if Assigned(IntraReducedTiles) then
      TTile.Array1DDispose(IntraReducedTiles);
    IntraReducedTiles := TTile.Array1DNew(nbTiles, True, True);
    SetLength(IntraReducedTileIndexes, Encoder.FTileMapHeight, Encoder.FTileMapWidth);

    for iCluster := 0 to High(YakmoCentroids) do
    begin
      Tile := IntraReducedTiles[iCluster];

      for iDCT := 0 to TParallelMiniBatchKMeans.CDCTVectorSize - 1 do
        DCTDouble[iDCT] := NanDef(YakmoCentroids[iCluster, iDCT], 0.0);

      best := Infinity;
      bestIdx := -1;
      Tile^.Active := True;
      for iDS := 0 to High(YakmoClusters) do
        if YakmoClusters[iDS] = iCluster then
        begin
          Inc(Tile^.UseCount);

          d := CompareEuclidean(@YakmoDataset[iDS, 0], @DCTDouble[0], TParallelMiniBatchKMeans.CDCTVectorSize);

          if d < best then
          begin
            best := d;
            bestIdx := iDS;
          end;
        end;

      if bestIdx >= 0 then
        Tile^.CopyPalPixelsFrom(FrameTiles[bestIdx]^);
    end;

    // update tilemap / tile indexes

    iDS := 0;
    for sy := 0 to Encoder.FTileMapHeight - 1 do
      for sx := 0 to Encoder.FTileMapWidth - 1 do
      begin
        TMI := @TileMap[sy, sx];
        iCluster := YakmoClusters[iDS];

        IntraReducedTileIndexes[sy, sx] := iCluster;

        TMI^.IsPredicted := False;

        Inc(iDS);
      end;

    WriteLn('KF: ', Index:8, ', TileCount: ', Length(IntraReducedTiles):8, ' /', ATargetTileCount:8);
  finally
    ReleaseFrameTiles;
  end;
end;

{ TTilingEncoder }

procedure TTilingEncoder.InitLuts;
var
  pvm: TPsyVisMode;
  c, g, i, v, u, y, x: Int64;
begin
  // gamma

  for g := -1 to High(FGamma) do
    for i := 0 to High(Byte) do
      if g >= 0 then
        FGammaCorLut[g, i] := power(i / 255.0, FGamma[g])
      else
        FGammaCorLut[g, i] := i / 255.0;

  // DCTs / inverse DCTs

  for pvm := Low(TPsyVisMode) to High(TPsyVisMode) do
  begin
    i := 0;
    for c := 0 to cColorCpns - 1 do
      for v := 0 to cTileWidth - 1 do
        for u := 0 to cTileWidth - 1 do
          for y := 0 to cTileWidth - 1 do
            for x := 0 to cTileWidth - 1 do
            begin
              case pvm of
                pvsDCT:
                begin
                  FDCTLut[pvm, i] := cos((x + 0.5) * u * PI / (cTileWidth)) * cos((y + 0.5) * v * PI / (cTileWidth)) * cDCTUVRatio[Min(v, 7), Min(u, 7)];
                  FInvDCTLutDouble[pvm, i] := cos((u + 0.5) * x * PI / (cTileWidth)) * cos((v + 0.5) * y * PI / (cTileWidth)) * cDCTUVRatio[Min(y, 7), Min(x, 7)] * 2 / (cTileWidth) * 2 / (cTileWidth);
                end;
                pvsSpeDCT:
                begin
                  FDCTLut[pvm, i] := cos((x + 0.5) * u * PI / (cTileWidth * 2)) * cos((y + 0.5) * v * PI / (cTileWidth * 2)) * cDCTUVRatio[Min(v, 7), Min(u, 7)];
                  FInvDCTLutDouble[pvm, i] := NaN;
                end;
                pvsWavelets_Legacy:
                begin
                  // nothing
                end;
                pvsWeightedDCT:
                begin
                  FDCTLut[pvm, i] := FDCTLut[pvsDCT, i] * cJPEGWeights[c, v, u];
                  FInvDCTLutDouble[pvm, i] := FInvDCTLutDouble[pvsDCT, i] / cJPEGWeights[c, y, x];
                end;
                pvsWeightedSpeDCT:
                begin
                  FDCTLut[pvm, i] := FDCTLut[pvsSpeDCT, i] * cJPEGWeights[c, v, u];
                  FInvDCTLutDouble[pvm, i] := NaN;
                end;
                pvsPSNRHVS:
                begin
                  FDCTLut[pvm, i] := FDCTLut[pvsDCT, i] * cPSNRWeights[c, v, u];
                  FInvDCTLutDouble[pvm, i] := FInvDCTLutDouble[pvsDCT, i] / cPSNRWeights[c, y, x];
                end
                else
                  Assert(False);
              end;

              Inc(i);
            end;
  end;

  // Snake

  for i := 0 to Sqr(cTileWidth) - 1 do
    for c := 0 to cColorCpns - 1 do
      FDCTSnake[c * Sqr(cTileWidth) + i] := cDCTSnake[i] * cColorCpns + c;
end;

function TTilingEncoder.GammaCorrect(lut: Integer; x: Byte): TFloat;
begin
  Result := FGammaCorLut[lut, x];
end;

function TTilingEncoder.GammaUncorrect(lut: Integer; x: TFloat): Byte;
begin
  if lut >= 0 then
    x := power(Max(0, x), 1 / FGamma[lut]);
  Result := EnsureRange(Round(x * 255.0), 0, 255);
end;

procedure TTilingEncoder.Load;
var
  frmIdx, frmCnt, eqtc, startFrmIdx: Integer;
  fn: String;
  bmp: TPicture;
  wasAutoQ, manualKeyFrames: Boolean;
  qbTC: TFloat;
  FFMPEG: TFFMPEG;
begin
  eqtc := EqualQualityTileCount(FrameCount * FTileMapSize);
  wasAutoQ := (Length(FFrames) > 0) and (FGlobalTilingTileCount = round(FGlobalTilingQualityBasedTileCount * eqtc));

  ProgressRedraw(-1, '', esAll);

  FLoadedInputPath := '';
  ClearAll(False);

  ProgressRedraw(0, '', esLoad);

  // init Gamma LUTs

  InitLuts;

  // load video

  frmCnt := FFrameCountSetting;
  manualKeyFrames := False;
  FLoadedInputPath := FInputFileName;

  if FileExists(FLoadedInputPath) then
  begin
    FFMPEG := FFMPEG_Open(FLoadedInputPath, 1.0, True);
    try
      case FCropping of
        cmLetterbox:
          FScaling := Min(cMDScreenWidth / FFMPEG.DstWidth, cMDScreenHeight / FFMPEG.DstHeight);
        cmPanAndScan:
          FScaling := Max(cMDScreenWidth / FFMPEG.DstWidth, cMDScreenHeight / FFMPEG.DstHeight);
        else
          FScaling := 1.0;
      end;
    finally
      FFMPEG_Close(FFMPEG);
    end;

    FFMPEG := FFMPEG_Open(FLoadedInputPath, FScaling, False);
    try

      FFramesPerSecond := FFMPEG.FramesPerSecond;
      ReframeUI((Min(cMDScreenWidth, FFMPEG.DstWidth) - 1) div cTileWidth + 1, (Min(cMDScreenHeight, FFMPEG.DstHeight) - 1) div cTileWidth + 1);

      frmCnt := FFMPEG.FrameCount;
      if frmCnt > 0 then
        frmCnt := Max(0, frmCnt - FStartFrame);
      if FrameCountSetting > 0 then
        frmCnt := FrameCountSetting;

      WriteLn(frmCnt:8, ' frames, ', FScreenWidth:4, ' x ', FScreenHeight:4, ' @ ', FFramesPerSecond:6:3, ' fps');
    finally
      FFMPEG_Close(FFMPEG);
    end;
  end
  else
  begin
    FFramesPerSecond := 24.0;
    startFrmIdx := FStartFrame;
    manualKeyFrames := True;

    // automaticaly count frames if needed

    if frmCnt <= 0 then
    begin
      frmIdx := 0;
      repeat
        fn := Format(FLoadedInputPath, [frmIdx + startFrmIdx]);
        Inc(frmIdx);
      until not FileExists(fn);

      frmCnt := frmIdx - 1;
    end;

    // load frames bitmap data

    bmp := TPicture.Create;
    try
      bmp.Bitmap.PixelFormat:=pf32bit;
      bmp.LoadFromFile(Format(FLoadedInputPath, [startFrmIdx]));
      ReframeUI((bmp.Width - 1) div cTileWidth + 1, (bmp.Height - 1) div cTileWidth + 1);
    finally
      bmp.Free;
    end;
  end;

  ProgressRedraw(2, 'ProbeInputVideo');

  InitFrames(frmCnt);
  LoadInputVideo;

  ProgressRedraw(3, 'LoadInputVideo');

  FindKeyFrames(manualKeyFrames);

  if wasAutoQ or (FGlobalTilingTileCount <= 0) then
  begin
    qbTC := FGlobalTilingQualityBasedTileCount;
    SetGlobalTilingQualityBasedTileCount(0.0);
    SetGlobalTilingQualityBasedTileCount(qbTC);
  end;

  ProgressRedraw(4, 'FindKeyFrames');

  WriteLn(GetSettings);

  ProgressRedraw(5, 'PrintSettings');
end;

procedure TTilingEncoder.PreparePalettes;

  procedure DoPal(AIndex: PtrInt; AData: Pointer);
  begin
    FKeyFrames[AIndex].DoPalettization;
  end;

  procedure DoQuant(AIndex: PtrInt; AData: Pointer);
  var
    kfIdx, palIdx: Integer;
  begin
    DivMod(AIndex, FPaletteCountSetting, kfIdx, palIdx);
    FKeyFrames[kfIdx].DoQuantization(palIdx);
  end;

var
  iKF: Integer;
begin
  if Length(FFrames) = 0 then
    Exit;

  ProgressRedraw(0, '', esPreparePalettes);

  yakmo_set_num_threads(1);
  TMTPool.DoStandaloneLocalProc(@DoPal, 0, High(FKeyFrames), MaxThreadCount);

  ProgressRedraw(1, 'Palettization');

  TMTPool.DoStandaloneLocalProc(@DoQuant, 0, Length(FKeyFrames) * FPaletteCountSetting - 1, MaxThreadCount);

  ProgressRedraw(2, 'Quantization');

  OptimizePalettes;

  ProgressRedraw(3, 'OptimizePalettes');

  for iKF := 0 to High(FKeyFrames) do
    FKeyFrames[iKF].MakeShadowPalettes;

  ProgressRedraw(4, 'MakeShadowPalettes');
end;

procedure TTilingEncoder.Dither;

  procedure DoDitherFT(AIndex: PtrInt; AData: Pointer);
  var
    Frame: TFrame absolute AData;
    bestPal, iPal: Integer;
    v, best: Cardinal;
    HMirror, VMirror: Boolean;
    KF: TKeyFrame;
    Tile: PTile;
    PlainDCT, DCT: TDCT;
  begin
    Tile := Frame.FrameTiles[AIndex];

    KF := Frame.PKeyFrame;

    ComputeTilePsyVisFeatures(Tile^, pvsPSNRHVS, False, False, False, False, cColorCpns, nil, @PlainDCT[0]);

    bestPal := -1;
    best := High(Cardinal);
    for iPal := 0 to High(KF.Palettes) do
    begin
      DitherTile(Tile^, KF.Palettes[iPal].MixingPlan);
      ComputeTilePsyVisFeatures(Tile^, pvsPSNRHVS, True, False, False, False, cColorCpns, KF.Palettes[iPal].PaletteRGB, @DCT[0]);

      v := CompareEuclideanDCTPtr_asm(@PlainDCT[0], @DCT[0]);

      if v < best then
      begin
        best := v;
        bestPal := iPal;
      end;
    end;

    DitherTile(Tile^, KF.Palettes[bestPal].MixingPlan);
    Tile^.PalIdx := bestPal;
    Tile^.Error := best;

    GetTileHVMirrorHeuristics(Tile^, True, HMirror, VMirror);

    Tile^.HMirror_Initial := Tile^.HMirror_Initial xor HMirror;
    Tile^.VMirror_Initial := Tile^.VMirror_Initial xor VMirror;

    if HMirror then HMirrorTile(Tile^);
    if VMirror then VMirrorTile(Tile^);
  end;

var
  iFrm, iKF, iPal: Integer;
  Frame: TFrame;
  MTPool: TMTPool;
begin
  if Length(FFrames) = 0 then
    Exit;

  ProgressRedraw(0, '', esDither);

  // build ditherers
  for iKF := 0 to High(FKeyFrames) do
    for iPal := 0 to High(FKeyFrames[iKF].Palettes) do
      PreparePlan(FKeyFrames[iKF].Palettes[iPal].MixingPlan, FKeyFrames[iKF].Palettes[iPal].PaletteRGB);

  ProgressRedraw(1, 'BuildDitherers');

  MTPool := TMTPool.Create(MaxThreadCount);
  try
    for iFrm := 0 to High(FFrames) do
    begin
      Frame := FFrames[iFrm];

      Frame.AcquireFrameTiles;
      try
        MTPool.DoLocalProc(@DoDitherFT, 0, FTileMapSize - 1, Frame);
      finally
        Frame.CompressFrameTiles;
        Frame.ReleaseFrameTiles;
      end;

      Write(iFrm + 1:8, ' / ', Length(FFrames):8, #13);
    end;
  finally
    MTPool.Free;
  end;

  ProgressRedraw(2, 'Dither');
end;

procedure TTilingEncoder.PredictMotion;
var
  frmIdx, frmRelIdx, iBuf: Integer;
  isKFFF: Boolean;
  Frame: TFrame;
  FrameBuffer: TFrameBuffer;
  DCTBuffer: TDCTBuffer;
  MTPool: TMTPool;
begin
  if (Length(FFrames) = 0) or (FMotionPredictRadius <= 0) then
    Exit;

  ProgressRedraw(0, '', esPredict);

  MTPool := TMTPool.Create(MaxThreadCount);
  FrameBuffer := TFrameBuffer.Create(FMotionPredictMaxBufferedFrames + 1, FScreenHeight, FScreenWidth);
  DCTBuffer := TDCTBuffer.Create(FMotionPredictMaxBufferedFrames, PaletteCount, (FScreenHeight - cTileWidth + 1) * (FScreenWidth - cTileWidth + 1));
  try
    for frmIdx := 0 to High(FFrames) do
    begin
      Frame := FFrames[frmIdx];

      isKFFF := Frame.Index = Frame.PKeyFrame.StartFrame;
      frmRelIdx := Frame.Index - Frame.PKeyFrame.StartFrame;

      Frame.AcquireFrameTiles;
      try
        Frame.DirectBlit(MTPool, FrameBuffer.GetBuffer);

        if isKFFF then
        begin
          Frame.PrepareDCTs(MTPool, DCTBuffer.GetBuffer, FrameBuffer.GetBuffer);
          Frame.Predict(MTPool, FMotionPredictRadius, 0, DCTBuffer, FrameBuffer)
        end
        else
        begin
          for iBuf := 1 to Min(FMotionPredictMaxBufferedFrames, frmRelIdx) do
            Frame.Predict(MTPool, FMotionPredictRadius, iBuf, DCTBuffer, FrameBuffer);
          Frame.PrepareDCTs(MTPool, DCTBuffer.GetBuffer, FrameBuffer.GetBuffer);
        end;
      finally
        Frame.ReleaseFrameTiles;
      end;

      DCTBuffer.AdvanceFrame;
      FrameBuffer.AdvanceFrame;

      Write(frmIdx + 1:8, ' / ', Length(FFrames):8, #13);
    end;

    ProgressRedraw(1, 'PredictMotion');
  finally
    DCTBuffer.Free;
    FrameBuffer.Free;
    MTPool.Free;
  end;
end;

function TTilingEncoder.GRPSNR(x: Double; Data: Pointer): Double;
var
  GRData: PGRPSNRData absolute Data;
  frmIdx, sy, sx, yx, kfffUPCSum, kfNewUTC, kfIdx: Integer;
  isKFFF: Boolean;
  meanErr: UInt64;
  KFFFFactor: Double;
  Frame: TFrame;
  TMI: PTileMapItem;
begin
  meanErr := 0;
  GRData^.MeanPSNR := 0.0;
  GRData^.GlobalUnpredictedTileCount := 0;
  FillDWord(GRData^.KFFFUnpredictedTileCount[0], Length(FKeyFrames), 0);

  for frmIdx := 0 to High(FFrames) do
  begin
    Frame := FFrames[frmIdx];
    kfIdx := Frame.PKeyFrame.Index;
    isKFFF := Frame.Index = Frame.PKeyFrame.StartFrame;

    yx := 0;
    for sy := 0 to FTileMapHeight - 1 do
      for sx := 0 to FTileMapWidth - 1 do
      begin
        TMI := @Frame.TileMap[sy, sx];

        // trim high (unfit) Errors

        if TMI^.Error < PSNRToEuclidean(Max(0.0, x - Frame.PSNRPenalties[yx])) then
        begin
          TMI^.IsPredicted := True;
          meanErr += TMI^.Error;
        end
        else
        begin
          TMI^.IsPredicted := False;
          Inc(GRData^.GlobalUnpredictedTileCount);
          Inc(GRData^.KFFFUnpredictedTileCount[kfIdx], Ord(isKFFF));
        end;

        Inc(yx);
      end;
  end;

  meanErr := iDivDef(meanErr, Length(FFrames) * FTileMapSize - GRData^.GlobalUnpredictedTileCount, 0);
  GRData^.MeanPSNR := EuclideanToPSNR(meanErr);

  kfffUPCSum := SumInt(GRData^.KFFFUnpredictedTileCount);

  KFFFFactor := DivDef(EqualQualityTileCount(kfffUPCSum), EqualQualityTileCount(GRData^.GlobalUnpredictedTileCount), 1.0);
  GRData^.KFFFGrowFactor := DivDef(GRData^.GlobalUnpredictedTileCount * KFFFFactor, kfffUPCSum, 1.0);

  for kfIdx := 0 to High(FKeyFrames) do
  begin
    kfNewUTC := EnsureRange(Ceil(GRData^.KFFFUnpredictedTileCount[kfIdx] * GRData^.KFFFGrowFactor), 2, FTileMapSize);
    GRData^.GlobalUnpredictedTileCount += kfNewUTC - GRData^.KFFFUnpredictedTileCount[kfIdx];
  end;

  WriteLn('Threshold: ', x:9:3, ', Mean PSNR: ', GRData^.MeanPSNR:9:3, ', TileCount: ', GRData^.GlobalUnpredictedTileCount:8);

  if GRData^.OnTileCount then
    Result := GRData^.GlobalUnpredictedTileCount
  else
    Result := GRData^.MeanPSNR;
end;

function TTilingEncoder.SolveTileCount(ATileCount: Integer): TGRPSNRData;
begin
  Result.OnTileCount := True;
  Result.MeanPSNR := 0;
  Result.GlobalUnpredictedTileCount := 0;
  SetLength(Result.KFFFUnpredictedTileCount, Length(FKeyFrames));
  GoldenRatioSearch(@GRPSNR, 0.0, cBestPSNR, ATileCount, cPSNRPrecision, 0.5, @Result);
end;

procedure TTilingEncoder.TransferTiles;
var
  doneFrameCount: Integer;
  newTIdx: Integer;

  procedure DoTransfer(AIndex: PtrInt; AData: Pointer);
  var
    tIdx, sx, sy, irBaseTIdx: Integer;
    Frame: TFrame;
    Tile: PTile;
    TMI: PTileMapItem;
  begin
    Frame := FFrames[AIndex];

    if Assigned(Frame.IntraReducedTiles) then
    begin
      irBaseTIdx := InterLockedExchangeAdd(newTIdx, Length(Frame.IntraReducedTiles));

      for tIdx := 0 to High(Frame.IntraReducedTiles) do
      begin
        Tile := Tiles[tIdx + irBaseTIdx];
        Tile^.CopyFrom(Frame.IntraReducedTiles[tIdx]^);
      end;

      for sy := 0 to FTileMapHeight - 1 do
        for sx := 0 to FTileMapWidth - 1 do
        begin
          TMI := @Frame.TileMap[sy, sx];

          TMI^.TileIdx := Frame.IntraReducedTileIndexes[sy, sx] + irBaseTIdx;
        end;
    end
    else
    begin
      Frame.AcquireFrameTiles;
      try
        for sy := 0 to FTileMapHeight - 1 do
          for sx := 0 to FTileMapWidth - 1 do
          begin
            TMI := @Frame.TileMap[sy, sx];

            if not TMI^.IsPredicted then
            begin
              tIdx := InterLockedExchangeAdd(newTIdx, 1);

              Tile := Tiles[tIdx];
              Tile^.CopyFrom(Frame.FrameTiles[sy * FTileMapWidth + sx]^);

              TMI^.TileIdx := tIdx;
            end
            else
            begin
              TMI^.TileIdx := -1;
            end;
          end;

        Write(InterLockedIncrement(doneFrameCount):8, ' / ', Length(FFrames):8, #13);

      finally
        Frame.ReleaseFrameTiles;
      end;
    end;
  end;

var
  frmIdx, tileCount: Integer;
  Frame: TFrame;
begin
  tileCount := 0;
  for frmIdx := 0 to High(FFrames) do
  begin
    Frame := FFrames[frmIdx];

    if Length(Frame.IntraReducedTiles) <> 0 then
      tileCount += Length(Frame.IntraReducedTiles)
    else
      tileCount += Frame.GetUnpredictedTileCount;
  end;

  TTile.Array1DDispose(FTiles);
  FTiles := TTile.Array1DNew(tileCount, True, True);

  doneFrameCount := 0;
  newTIdx := 0;

  TMTPool.DoStandaloneLocalProc(@DoTransfer, 0, High(FFrames), MaxThreadCount);

  Assert(newTIdx = tileCount);

  WriteLn('TransferTiles:', Length(Tiles):12, ' / ', Length(FFrames) * FTileMapSize:12,  ' transfered tiles, (', Length(Tiles) * 100.0 / (Length(FFrames) * FTileMapSize):4:3, '%)');
end;

procedure TTilingEncoder.Reduce;
var
  kfIdx: Integer;
  GRPSNRData: TGRPSNRData;
  KF: TKeyFrame;
  Frame: TFrame;
begin
  if Length(FFrames) = 0 then
    Exit;

  ProgressRedraw(0, '', esReduce);

  GRPSNRData := SolveTileCount(FGlobalTilingTileCount);

  ProgressRedraw(1, 'Solve');

  WriteLn('KF first frame tile count grow factor: ', GRPSNRData.KFFFGrowFactor:9:3);

  for kfIdx := 0 to High(FKeyFrames) do
  begin
    KF := FKeyFrames[kfIdx];
    Frame := FFrames[KF.StartFrame];

    Frame.IntraReduce(Max(2, Ceil(GRPSNRData.KFFFUnpredictedTileCount[kfIdx] * GRPSNRData.KFFFGrowFactor)));
  end;

  ProgressRedraw(2, 'KeyFrameFirstFrameReduce');

  TransferTiles;
  MakeTilesUnique(False);
  ReindexTiles(False);

  ProgressRedraw(3, 'TransferTiles');
end;


procedure TTilingEncoder.Reconstruct;
var
  kfIdx, frmIdx, frmRelIdx, iBuf: Integer;
  isKFFF: Boolean;
  Frame: TFrame;
  FrameBuffer: TFrameBuffer;
  DCTBuffer: TDCTBuffer;
  MTPool: TMTPool;
begin
  if Length(FFrames) = 0 then
    Exit;

  ProgressRedraw(0, '', esReconstruct);

  FKeyFramesLeft := Length(FKeyFrames);

  ProgressRedraw(1, 'PrepareReconstruct', esReconstruct);

  MTPool := TMTPool.Create(MaxThreadCount);
  FrameBuffer := TFrameBuffer.Create(FMotionPredictMaxBufferedFrames + 1, FScreenHeight, FScreenWidth);
  DCTBuffer := TDCTBuffer.Create(FMotionPredictMaxBufferedFrames, PaletteCount, (FScreenHeight - cTileWidth + 1) * (FScreenWidth - cTileWidth + 1));
  try
    for kfIdx := 0 to High(FKeyFrames) do
    begin
      PrepareReconstruct(kfIdx);
      try
        for frmIdx := FKeyFrames[kfIdx].StartFrame to FKeyFrames[kfIdx].EndFrame do
        begin
          Frame := FFrames[frmIdx];

          isKFFF := Frame.Index = Frame.PKeyFrame.StartFrame;
          frmRelIdx := Frame.Index - Frame.PKeyFrame.StartFrame;

          Frame.AcquireFrameTiles;
          try
            Frame.ResetTileMap(True, True);

            Frame.Reconstruct(MTPool);

            if not isKFFF then
              for iBuf := Min(FMotionPredictMaxBufferedFrames, frmRelIdx) downto 1 do
                Frame.Predict(MTPool, FMotionPredictRadius, iBuf, DCTBuffer, FrameBuffer);

            Frame.PredictedBlit(MTPool, FrameBuffer);
            Frame.PrepareDCTs(MTPool, DCTBuffer.GetBuffer, FrameBuffer.GetBuffer);
          finally
            Frame.ReleaseFrameTiles;
          end;

          DCTBuffer.AdvanceFrame;
          FrameBuffer.AdvanceFrame;

          Frame.PKeyFrame.LogPSNR;

          Write(frmIdx + 1:8, ' / ', Length(FFrames):8, #13);
        end;
      finally
        FinishReconstruct;
      end;
    end;
  finally
    DCTBuffer.Free;
    FrameBuffer.Free;
    MTPool.Free;
  end;

  ProgressRedraw(2, 'Reconstruct', esReconstruct);
end;

procedure TTilingEncoder.Reindex(AStep: TEncoderStep);

  procedure HandleTileIndex(ATileIndex: Integer);
  begin
    if ATileIndex >= 0 then
    begin
      Inc(Tiles[ATileIndex]^.UseCount);
      Tiles[ATileIndex]^.Active := True;
    end;
  end;

var
  frmIdx, sx, sy: Integer;
  tidx: Int64;
  TMI: PTileMapItem;
begin
  if FrameCount = 0 then
    Exit;

  ProgressRedraw(0, '', AStep);

  MakeTilesUnique(False);

  ProgressRedraw(1, 'MakeTilesUnique');

  for tidx := 0 to High(Tiles) do
  begin
    Tiles[tidx]^.UseCount := 0;
    Tiles[tidx]^.Active := False;
  end;

  for frmIdx := 0 to High(FFrames) do
    for sy := 0 to FTileMapHeight - 1 do
      for sx := 0 to FTileMapWidth - 1 do
      begin
        TMI := @FFrames[frmIdx].TileMap[sy, sx];

        HandleTileIndex(TMI^.TileIdx);
      end;

  ProgressRedraw(2, 'UseCount');

  ReindexTiles(False);

  ProgressRedraw(3, 'Sort');
end;

procedure TTilingEncoder.Save;
var
  fs: TBufferedFileStream;
begin
  if Length(FFrames) = 0 then
    Exit;

  ProgressRedraw(0, '', esSave);

  fs := TBufferedFileStream.Create(FOutputFileName, fmCreate or fmShareDenyWrite);
  try
    SaveStream(fs);
  finally
    fs.Free;
  end;

  ProgressRedraw(1, '');
end;

procedure TTilingEncoder.ReloadGTM(AFileName: String; AloadSettingsOnly: Boolean);
var
  fs: TBufferedFileStream;
begin
  ProgressRedraw(0, '', esLoad);

  fs := TBufferedFileStream.Create(AFileName, fmOpenRead or fmShareDenyWrite);
  try
    //LoadStream(fs, AloadSettingsOnly);
  finally
    fs.Free;
  end;

  ProgressRedraw(cEncoderStepLen[esLoad], 'ReloadGTM');
end;

procedure TTilingEncoder.GeneratePNGs(AInput: Boolean);
var
  palPict: TPortableNetworkGraphic;
  kfIdx, frmIdx, palIdx, colIdx : Integer;
  page: TRenderPage;
  palData: TStringList;
  BMP: TBitmap;
begin
  palPict := TFastPortableNetworkGraphic.Create;

  palPict.Width := FScreenWidth;
  palPict.Height := FScreenHeight;
  palPict.PixelFormat := pf24bit;

  palData := TStringList.Create;
  try
    page := rpOutput;
    BMP := FOutputBitmap;
    if AInput then
    begin
      page := rpInput;
      BMP := FInputBitmap;
    end;

    palData.Clear;
    for kfIdx := 0 to High(FKeyFrames) do
      for palIdx := 0 to High(FKeyFrames[kfIdx].Palettes) do
        for colIdx := 0 to FPaletteSize - 1 do
          palData.Add(IntToHex($ff000000 or FKeyFrames[kfIdx].Palettes[palIdx].PaletteRGB[colIdx], 8));
    palData.SaveToFile(ChangeFileExt(FOutputFileName, '.txt'));

    for frmIdx := 0 to High(FFrames) do
    begin
      RenderFrame(frmIdx, page);

      palPict.Canvas.Draw(0, 0, BMP);
      palPict.SaveToFile(Format('%s_%.4d.png', [ChangeFileExt(FOutputFileName, ''), frmIdx]));
    end;
  finally
    palPict.Free;
    palData.Free;

    Render;
  end;
end;

procedure TTilingEncoder.GenerateY4M(AFileName: String; AInput: Boolean);
var
  fx, fy, frmIdx: Integer;
  page: TRenderPage;
  fs: TBufferedFileStream;
  Header, FrameHeader: String;
  ptr: PByte;
  yf, uf, vf: TFloat;
  r, g, b: Byte;
  py, pu, pv: PByte;
  FrameData: TByteDynArray;
  BMP: TBitmap;
begin
  fs := TBufferedFileStream.Create(AFileName, fmCreate or fmShareDenyWrite);
  try
    Header := Format('YUV4MPEG2 W%d H%d F%d:1000000 Ip C444 XCOLORRANGE=FULL'#10, [FTileMapWidth * cTileWidth, FTileMapHeight * cTileWidth, round(FFramesPerSecond * 1000000)]);
    fs.Write(Header[1], length(Header));

    SetLength(FrameData, FTileMapWidth * cTileWidth * FTileMapHeight * cTileWidth * cColorCpns);

    page := rpOutput;
    BMP := FOutputBitmap;
    if AInput then
    begin
      page := rpInput;
      BMP := FInputBitmap;
    end;

    for frmIdx := 0 to High(FFrames) do
    begin
      FrameHeader := 'FRAME '#10;
      fs.Write(FrameHeader[1], Length(FrameHeader));

      RenderFrame(frmIdx, page);

      py := @FrameData[0 * Length(FrameData) div cColorCpns];
      pu := @FrameData[1 * Length(FrameData) div cColorCpns];
      pv := @FrameData[2 * Length(FrameData) div cColorCpns];

      BMP.BeginUpdate;
      try
        for fy := 0 to BMP.Height - 1 do
        begin
          ptr := PByte(BMP.ScanLine[fy]);
          for fx := 0 to BMP.Width - 1 do
          begin
            b := ptr^; Inc(ptr);
            g := ptr^; Inc(ptr);
            r := ptr^; Inc(ptr);
            Inc(ptr); // alpha

            RGBToYUV(r, g, b, yf, uf, vf, 1.0);

            py^ := EnsureRange(Round(yf), 0, High(Byte)); Inc(py);
            pu^ := EnsureRange(Round(uf + 128.0), 0, High(Byte)); Inc(pu);
            pv^ := EnsureRange(Round(vf + 128.0), 0, High(Byte)); Inc(pv);
          end;
        end;
      finally
        BMP.EndUpdate;
      end;

      fs.Write(FrameData[0], Length(FrameData));
    end;
  finally
    fs.Free;

    Render;
  end;
end;

function TTilingEncoder.PearsonCorrelation(const x: TFloatDynArray; const y: TFloatDynArray): TFloat;
var
  mx, my, num, den, denx, deny: TFloat;
  i: Integer;
begin
  Assert(Length(x) = Length(y));

  mx := mean(x);
  my := mean(y);

  num := 0.0;
  denx := 0.0;
  deny := 0.0;
  for i := 0 to High(x) do
  begin
    num += (x[i] - mx) * (y[i] - my);
    denx += sqr(x[i] - mx);
    deny += sqr(y[i] - my);
  end;

  denx := sqrt(denx);
  deny := sqrt(deny);
  den := denx * deny;

  Result := 1.0;
  if den <> 0.0 then
    Result := num / den;
end;

function TTilingEncoder.GetKeyFrameCount: Integer;
begin
  Result := Length(FKeyFrames);
end;

function TTilingEncoder.GetPaletteCount: Integer;
begin
  Result := 0;
  if Length(FKeyFrames) > 0 then
    Result := Length(FKeyFrames[0].Palettes);
end;

function TTilingEncoder.GetTiles: PTileDynArray;
begin
  Result := FTiles;
end;

function TTilingEncoder.GetFrameCount: Integer;
begin
  Result := Length(FFrames);
end;

function TTilingEncoder.GetRenderGammaValue: Double;
begin
  Result := FGamma[1];
end;

function TTilingEncoder.GetRenderTilePageCount: Integer;
begin
  Result := (Length(FTiles) - 1) div FTileMapSize + 1;
end;

function TTilingEncoder.GetSettings: AnsiString;
var
  tmpFN: String;
begin
  tmpFN := GetTempFileName;
  try
    SaveSettings(tmpFN);
    Result := ReadFileToString(tmpFN);
  finally
    DeleteFile(tmpFN);
  end;
end;

procedure TTilingEncoder.SetSettings(ASettings: AnsiString);
var
  tmpFN: String;
  fs: TFileStream;
begin
  tmpFN := GetTempFileName;
  try
    fs := TFileStream.Create(tmpFN, fmCreate or fmShareDenyWrite);
    try
      fs.Write(ASettings[1], Length(ASettings));
    finally
      fs.Free;
    end;
    LoadSettings(tmpFN);
  finally
    DeleteFile(tmpFN);
  end;
end;

procedure TTilingEncoder.PreparePlan(var Plan: TMixingPlan; const pal: array of Integer);
var
  i, cnt, r, g, b: Integer;
begin
  FillChar(Plan, SizeOf(Plan), 0);

  Plan.Y2MixedColors := FDitheringYliluoma2MixedColors;
  SetLength(Plan.LumaPal, length(pal));
  SetLength(Plan.Y2Palette, length(pal));
  SetLength(Plan.Remap, length(pal));

  cnt := 0;
  for i := 0 to High(pal) do
  begin
    if pal[i] = cDitheringNullColor then
      Continue;

    FromRGB(pal[i], r, g, b);

    Plan.LumaPal[cnt] := r*cRedMul + g*cGreenMul + b*cBlueMul;

    Plan.Y2Palette[cnt][0] := r;
    Plan.Y2Palette[cnt][1] := g;
    Plan.Y2Palette[cnt][2] := b;
    Plan.Y2Palette[cnt][3] := Plan.LumaPal[cnt] div cLumaDiv;

    Plan.Remap[cnt] := i;
    Inc(cnt);
  end;

  SetLength(Plan.LumaPal, cnt);
  SetLength(Plan.Y2Palette, cnt);
  SetLength(Plan.Remap, cnt);
end;

procedure TTilingEncoder.TerminatePlan(var Plan: TMixingPlan);
begin
  SetLength(Plan.LumaPal, 0);
  SetLength(Plan.Y2Palette, 0);
  SetLength(Plan.Remap, 0);
end;

function PlanCompareLuma(Item1,Item2,UserParameter:Pointer):Integer;
var
  pi1, pi2: PInteger;
begin
  pi1 := PInteger(UserParameter);
  pi2 := PInteger(UserParameter);

  Inc(pi1, PByte(Item1)^);
  Inc(pi2, PByte(Item2)^);

  Result := CompareValue(pi1^, pi2^);
end;

class function TTilingEncoder.ColorCompare(r1, g1, b1, r2, g2, b2: Double): Double;
var
  luma1, luma2, lumadiff, diffR, diffG, diffB: Double;
begin
  luma1 := (r1 * cRedMul + g1 * cGreenMul + b1 * cBlueMul) * (1.0 / (cLumaDiv * 255.0));
  luma2 := (r2 * cRedMul + g2 * cGreenMul + b2 * cBlueMul) *  (1.0 / (cLumaDiv * 255.0));
  lumadiff := luma1 - luma2;
  diffR := (r1 - r2) * (1.0 / 255.0);
  diffG := (g1 - g2) * (1.0 / 255.0);
  diffB := (b1 - b2) * (1.0 / 255.0);
  Result := (diffR * diffR) * (cRedMul * 0.75);
  Result += (diffG * diffG) * (cGreenMul * 0.75);
  Result += (diffB * diffB) * (cBlueMul * 0.75);
  Result += lumadiff * lumadiff;
end;

function TTilingEncoder.DeviseBestMixingPlanYliluoma(var Plan: TMixingPlan; col: Integer; var List: array of Byte): Integer;
var
  r, g, b: Integer;
  t, index, max_test_count, plan_count, chosen_amount, chosen: Integer;
  least_penalty, penalty: Double;
  so_far, sum, add: array[0..3] of Integer;
begin
  FromRGB(col, r, g, b);

  plan_count := 0;
  so_far[0] := 0; so_far[1] := 0; so_far[2] := 0; so_far[3] := 0;

  while plan_count < Plan.Y2MixedColors do
  begin
    max_test_count := IfThen(plan_count = 0, 1, plan_count);

    chosen_amount := 1;
    chosen := 0;

    least_penalty := Infinity;

    for index := 0 to High(Plan.Y2Palette) do
    begin
      sum[0] := so_far[0]; sum[1] := so_far[1]; sum[2] := so_far[2]; sum[3] := so_far[3];
      add[0] := Plan.Y2Palette[index][0]; add[1] := Plan.Y2Palette[index][1]; add[2] := Plan.Y2Palette[index][2]; add[3] := Plan.Y2Palette[index][3];

      for t := plan_count + 1 to plan_count + max_test_count do
      begin
        sum[0] += add[0];
        sum[1] += add[1];
        sum[2] += add[2];

        add[0] += 1;
        add[1] += 1;
        add[2] += 1;

        penalty := ColorCompare(r, g, b, sum[0] / t, sum[1] / t, sum[2] / t);

        if penalty < least_penalty then
        begin
          least_penalty := penalty;
          chosen := index;
          chosen_amount := t - plan_count;
        end;
      end;
    end;

    chosen_amount := Min(chosen_amount, Length(List) - plan_count);
    FillByte(List[plan_count], chosen_amount, chosen);
    Inc(plan_count, chosen_amount);

    so_far[0] += Plan.Y2Palette[chosen][0] * chosen_amount;
    so_far[1] += Plan.Y2Palette[chosen][1] * chosen_amount;
    so_far[2] += Plan.Y2Palette[chosen][2] * chosen_amount;
    so_far[3] += Plan.Y2Palette[chosen][3] * chosen_amount;
  end;

  QuickSort(List[0], 0, plan_count - 1, SizeOf(Byte), @PlanCompareLuma, @Plan.LumaPal[0]);

  Result := plan_count;
end;

procedure TTilingEncoder.DeviseBestMixingPlanThomasKnoll(var Plan: TMixingPlan; col: Integer; var List: array of Byte);
const
  CErrorMultiplier = 0.09;
var
  index, chosen, c: Integer;
  src : array[0..2] of Byte;
  s, t, e: array[0..2] of Double;
  least_penalty, penalty: Double;
begin
  FromRGB(col, src[0], src[1], src[2]);

  s[0] := src[0];
  s[1] := src[1];
  s[2] := src[2];

  e[0] := 0;
  e[1] := 0;
  e[2] := 0;

  for c := 0 to cDitheringLen - 1 do
  begin
    t[0] := EnsureRange(s[0] + e[0] * CErrorMultiplier, 0.0, 255.0);
    t[1] := EnsureRange(s[1] + e[1] * CErrorMultiplier, 0.0, 255.0);
    t[2] := EnsureRange(s[2] + e[2] * CErrorMultiplier, 0.0, 255.0);


    least_penalty := Infinity;
    chosen := c mod length(Plan.Y2Palette);
    for index := 0 to length(Plan.Y2Palette) - 1 do
    begin
      penalty := ColorCompare(t[0], t[1], t[2], Plan.Y2Palette[index][0], Plan.Y2Palette[index][1], Plan.Y2Palette[index][2]);
      if penalty < least_penalty then
      begin
        least_penalty := penalty;
        chosen := index;
      end;
    end;

    List[c] := chosen;

    e[0] += s[0];
    e[1] += s[1];
    e[2] += s[2];

    e[0] -= Plan.Y2Palette[chosen][0];
    e[1] -= Plan.Y2Palette[chosen][1];
    e[2] -= Plan.Y2Palette[chosen][2];
  end;

  QuickSort(List[0], 0, cDitheringLen - 1, SizeOf(Byte), @PlanCompareLuma, @Plan.LumaPal[0]);
end;

function TTilingEncoder.GetTileCount(AActiveOnly: Boolean): Integer;
var
  tidx: Int64;
begin
  if AActiveOnly then
  begin
   Result := 0;
    for tidx := 0 to High(Tiles) do
      if Tiles[tidx]^.Active then
        Inc(Result);
  end
  else
  begin
    Result := Length(Tiles);
  end;
end;

procedure TTilingEncoder.ReframeUI(AWidth, AHeight: Integer);
begin
  FTileMapWidth := AWidth;
  FTileMapHeight := AHeight;

  FTileMapSize := FTileMapWidth * FTileMapHeight;
  FScreenWidth := FTileMapWidth * cTileWidth;
  FScreenHeight := FTileMapHeight * cTileWidth;

  FRenderFrameBuffer.Free;
  FRenderFrameBuffer := TFrameBuffer.Create(FMotionPredictMaxBufferedFrames + 1, FScreenHeight, FScreenWidth);

  FInputBitmap.Width:=FScreenWidth;
  FInputBitmap.Height:=FScreenHeight;
  FInputBitmap.PixelFormat:=pf32bit;

  FOutputBitmap.Width:=FScreenWidth;
  FOutputBitmap.Height:=FScreenHeight;
  FOutputBitmap.PixelFormat:=pf32bit;

  FTilesBitmap.Width:=FScreenWidth;
  FTilesBitmap.Height:=FScreenHeight;
  FTilesBitmap.PixelFormat:=pf32bit;
end;

procedure TTilingEncoder.InitFrames(AFrameCount: Integer);
var
  frmIdx: Integer;
begin
  SetLength(FFrames, AFrameCount);
  for frmIdx := 0 to High(FFrames) do
    FFrames[frmIdx] := TFrame.Create(Self, frmIdx);
end;

procedure TTilingEncoder.DitherTile(var ATile: TTile; var Plan: TMixingPlan);
var
  x, y: Integer;
  count, map_value: Integer;
  TKList: array[0 .. cDitheringLen - 1] of Byte;
  YilList: array[0 .. cDitheringListLen - 1] of Byte;
begin
  // put tile back in its natural mirrors for ordered dithering to work properly
  if ATile.HMirror_Initial then HMirrorTile(ATile);
  if ATile.VMirror_Initial then VMirrorTile(ATile);
  try
    if FDitheringUseThomasKnoll then
    begin
      for y := 0 to (cTileWidth - 1) do
        for x := 0 to (cTileWidth - 1) do
        begin
          map_value := cDitheringMap[((y and 7) shl 3) or (x and 7)];
          DeviseBestMixingPlanThomasKnoll(Plan, ATile.RGBPixels[y, x], TKList);
          ATile.PalPixels[y, x] := Plan.Remap[TKList[map_value]];
        end;
    end
    else
    begin
      for y := 0 to (cTileWidth - 1) do
        for x := 0 to (cTileWidth - 1) do
        begin
          map_value := cDitheringMap[((y and 7) shl 3) or (x and 7)];
          count := DeviseBestMixingPlanYliluoma(Plan, ATile.RGBPixels[y, x], YilList);
          map_value := (map_value * count) shr 6;
          ATile.PalPixels[y, x] := Plan.Remap[YilList[map_value]];
        end;
    end;
  finally
    if ATile.HMirror_Initial then HMirrorTile(ATile);
    if ATile.VMirror_Initial then VMirrorTile(ATile);
  end;
end;

class function TTilingEncoder.GetTileHighestSameIndexCount(const ATile: TTile): Byte;
var
  iStat, tx, ty: Integer;
  stats: array[0 .. cMDPaletteSize - 1] of Byte;
begin
  FillChar(stats, SizeOf(stats), 0);

  for ty := 0 to cTileWidth - 1 do
    for tx := 0 to cTileWidth - 1 do
      Inc(stats[ATile.PalPixels[ty, tx]]);

  Result := 0;
  for iStat := 0 to High(stats) do
    if stats[iStat] >= Result then
      Result := stats[iStat];
end;

procedure TTilingEncoder.SetDitheringYliluoma2MixedColors(AValue: Integer);
begin
  if FDitheringYliluoma2MixedColors = AValue then Exit;
  FDitheringYliluoma2MixedColors := EnsureRange(AValue, 1, 16);
end;

procedure TTilingEncoder.SetFrameCountSetting(AValue: Integer);
begin
  if FFrameCountSetting = AValue then Exit;
  FFrameCountSetting := Max(0, AValue);
end;

procedure TTilingEncoder.SetFramesPerSecond(AValue: Double);
begin
  if FFramesPerSecond = AValue then Exit;
  FFramesPerSecond := Max(0.0, AValue);
end;

procedure TTilingEncoder.SetMaxThreadCount(AValue: Integer);
begin
 if FMaxThreadCount = AValue then Exit;
 FMaxThreadCount := max(1, AValue);
end;

procedure TTilingEncoder.SetPaletteCountSetting(AValue: Integer);
begin
  if FPaletteCountSetting = AValue then Exit;
  FPaletteCountSetting := EnsureRange(AValue, 1, cMDPaletteCount);
end;

procedure TTilingEncoder.SetPaletteSize(AValue: Integer);
begin
  if FPaletteSize = AValue then Exit;
  FPaletteSize := EnsureRange(AValue, 2, cMDPaletteSize);
end;

procedure TTilingEncoder.SetRenderUseGamma(AValue: Boolean);
begin
  if FRenderUseGamma = AValue then Exit;
  FRenderUseGamma := AValue;
end;

procedure TTilingEncoder.SetShotTransCorrelLoThres(AValue: Double);
begin
 if FShotTransCorrelLoThres = AValue then Exit;
 FShotTransCorrelLoThres := EnsureRange(AValue, -1.0, 1.0);
end;

procedure TTilingEncoder.SetShotTransMaxSecondsPerKF(AValue: Double);
begin
 if FShotTransMaxSecondsPerKF = AValue then Exit;
 FShotTransMaxSecondsPerKF := max(0.0, AValue);
end;

procedure TTilingEncoder.SetShotTransMinSecondsPerKF(AValue: Double);
begin
 if FShotTransMinSecondsPerKF = AValue then Exit;
 FShotTransMinSecondsPerKF := max(0.0, AValue);
end;

procedure TTilingEncoder.SetStartFrame(AValue: Integer);
begin
  if FStartFrame = AValue then Exit;
  FStartFrame := Max(0, AValue);
end;

procedure TTilingEncoder.SetRenderFrameIndex(AValue: Integer);
begin
  if FRenderFrameIndex = AValue then Exit;
  FRenderFrameIndex := EnsureRange(AValue, 0, High(FFrames));
  FRenderOutputDirty := FRenderOutputDirty or not InRange(AValue, FRenderOuptutFrameIndex, FRenderOuptutFrameIndex + 1);
end;

procedure TTilingEncoder.SetRenderGammaValue(AValue: Double);
begin
  if SameValue(FGamma[1], AValue) then Exit;
  FGamma[1] := Max(0.0, AValue);
  InitLuts;
end;

procedure TTilingEncoder.SetRenderMirrored(AValue: Boolean);
begin
  if FRenderMirrored = AValue then Exit;
  FRenderMirrored := AValue;
  FRenderOutputDirty := True;
end;

procedure TTilingEncoder.SetRenderOutputDithered(AValue: Boolean);
begin
  if FRenderOutputDithered = AValue then Exit;
  FRenderOutputDithered := AValue;
  FRenderOutputDirty := True;
end;

procedure TTilingEncoder.SetRenderPage(AValue: TRenderPage);
begin
  if FRenderPage = AValue then Exit;
  FRenderPage := AValue;
  FRenderOutputDirty := FRenderOutputDirty or ((AValue = rpOutput) and not InRange(FRenderFrameIndex, FRenderOuptutFrameIndex, FRenderOuptutFrameIndex + 1));
end;

procedure TTilingEncoder.SetRenderPaletteIndex(AValue: Integer);
begin
  if FRenderPaletteIndex = AValue then Exit;
  FRenderPaletteIndex := EnsureRange(AValue, -1, PaletteCount - 1);
  FRenderOutputDirty := True;
end;

procedure TTilingEncoder.SetRenderPredicted(AValue: Boolean);
begin
  if FRenderPredicted = AValue then Exit;
  FRenderPredicted := AValue;
  FRenderOutputDirty := AValue;
end;

procedure TTilingEncoder.SetRenderTilePage(AValue: Integer);
begin
  if FRenderTilePage = AValue then Exit;
  FRenderTilePage := Max(0, AValue);
end;

procedure TTilingEncoder.SetMotionPredictRadius(AValue: Integer);
begin
  if FMotionPredictRadius = AValue then Exit;
  FMotionPredictRadius := EnsureRange(AValue, 0, -Low(ShortInt));
end;

procedure TTilingEncoder.SetMotionPredictMaxBufferedFrames(AValue: Integer);
begin
  if FMotionPredictMaxBufferedFrames = AValue then Exit;
  FMotionPredictMaxBufferedFrames := EnsureRange(AValue, 1, 4);
end;

procedure TTilingEncoder.SetGlobalTilingQualityBasedTileCount(AValue: Double);
var
  eqtc, RawTileCount: Int64;
begin
  if FGlobalTilingQualityBasedTileCount = AValue then Exit;
  FGlobalTilingQualityBasedTileCount := AValue;

  eqtc := EqualQualityTileCount(FrameCount * FTileMapSize);

  RawTileCount := Length(FFrames) * FTileMapSize;
  FGlobalTilingTileCount := min(round(AValue * eqtc), RawTileCount);
end;

procedure TTilingEncoder.SetGlobalTilingTileCount(AValue: Integer);
var
  RawTileCount: Integer;
begin
  if FGlobalTilingTileCount = AValue then Exit;
  FGlobalTilingTileCount := AValue;

  RawTileCount := Length(FFrames) * FTileMapSize;
  if RawTileCount <> 0 then
    FGlobalTilingTileCount := EnsureRange(FGlobalTilingTileCount, 0, RawTileCount)
  else
    FGlobalTilingTileCount := max(FGlobalTilingTileCount, 0);
end;

procedure TTilingEncoder.ConvertToCpnPixels(const ATile: TTile; FromPal, UseLAB, VMirror, HMirror: Boolean; const APalette: TIntegerDynArray; out ACpnPixels: TCpnPixels);

  procedure ToCpn(col, x, y: Integer);
  var
    r, g, b: Byte;
    yy, uu, vv: TFloat;
  begin
    FromRGB(col, r, g, b);

    if UseLAB then
    begin
      RGBToLAB(r, g, b, yy, uu, vv)
    end
    else
    begin
      RGBToYUV(r, g, b, yy, uu, vv, cDCTScale);
    end;

    ACpnPixels[0, y, x] := yy;
    ACpnPixels[1, y, x] := uu;
    ACpnPixels[2, y, x] := vv;
  end;

var
  x, y, xx, yy: Integer;
begin
  if FromPal then
  begin
    for y := 0 to (cTileWidth - 1) do
      for x := 0 to (cTileWidth - 1) do
      begin
        xx := x;
        yy := y;
        if HMirror then xx := cTileWidth - 1 - x;
        if VMirror then yy := cTileWidth - 1 - y;

        ToCpn(APalette[ATile.PalPixels[yy, xx]], x, y);
      end;
  end
  else
  begin
    for y := 0 to (cTileWidth - 1) do
      for x := 0 to (cTileWidth - 1) do
      begin
        xx := x;
        yy := y;
        if HMirror then xx := cTileWidth - 1 - x;
        if VMirror then yy := cTileWidth - 1 - y;

        ToCpn(ATile.RGBPixels[yy, xx], x, y);
      end;
  end;
end;

procedure TTilingEncoder.ComputeCpnPixelsPsyVisFeatures(const ACpnPixel: TCpnPixels; Mode: TPsyVisMode; ColorCpns: Integer; ADCT: PDCTScalar);
var
  u, v, cpn: Integer;
  z: Double;
  pLut: PSingle;
  pDCT: PSmallInt;
  pSnake: PInteger;
begin
  pDCT := @ADCT[0];
  pLut := @FDCTLut[Mode, 0];
  pSnake := @FDCTSnake[0];
  for cpn := 0 to ColorCpns - 1 do
    for v := 0 to cTileWidth - 1 do
      for u := 0 to cTileWidth - 1 do
      begin
  		  z := DCTInner_asm(@ACpnPixel[cpn, 0, 0], pLut);
        pDCT[pSnake^] := Round(z);
        Inc(pLut, Sqr(cTileWidth));
        Inc(pSnake);
      end;
end;

procedure TTilingEncoder.ComputeCpnPixelsPsyVisFeaturesDouble(const ACpnPixel: TCpnPixels; Mode: TPsyVisMode; ColorCpns: Integer; ADCT: PDouble);
var
  u, v, cpn: Integer;
  z: Double;
  pLut: PSingle;
  pDCT: PDouble;
  pSnake: PInteger;
begin
  pDCT := @ADCT[0];
  pLut := @FDCTLut[Mode, 0];
  pSnake := @FDCTSnake[0];
  for cpn := 0 to ColorCpns - 1 do
    for v := 0 to cTileWidth - 1 do
      for u := 0 to cTileWidth - 1 do
      begin
        z := DCTInner_asm(@ACpnPixel[cpn, 0, 0], pLut);
        pDCT[pSnake^] := z;
        Inc(pLut, Sqr(cTileWidth));
        Inc(pSnake);
      end;
end;

procedure TTilingEncoder.ComputeTilePsyVisFeatures(const ATile: TTile; Mode: TPsyVisMode; FromPal, UseLAB, VMirror,
  HMirror: Boolean; ColorCpns: Integer; const APalette: TIntegerDynArray; ADCT: PDCTScalar);
var
  LocalCpnPixels: TCpnPixels;
begin
  ConvertToCpnPixels(ATile, FromPal, UseLAB, VMirror, HMirror, APalette, LocalCpnPixels);
  ComputeCpnPixelsPsyVisFeatures(LocalCpnPixels, Mode, ColorCpns, @ADCT[0]);
end;

procedure TTilingEncoder.ComputeTilePsyVisFeaturesDouble(const ATile: TTile; Mode: TPsyVisMode; FromPal, UseLAB, VMirror,
  HMirror: Boolean; ColorCpns: Integer; const APalette: TIntegerDynArray; ADCT: PDouble);
var
  LocalCpnPixels: TCpnPixels;
begin
  ConvertToCpnPixels(ATile, FromPal, UseLAB, VMirror, HMirror, APalette, LocalCpnPixels);
  ComputeCpnPixelsPsyVisFeaturesDouble(LocalCpnPixels, Mode, ColorCpns, @ADCT[0]);
end;

procedure TTilingEncoder.ComputeInvTilePsyVisFeatures(DCT: PDouble; Mode: TPsyVisMode; UseLAB: Boolean; ColorCpns: Integer;
 var ATile: TTile);
var
  u, v, x, y, cpn: Integer;
  CpnPixels: TCpnPixelsDouble;
  pCpn, pLut, pDCT: PDouble;
  pSnake: PInteger;
  LocalDCT: array[0..cTileDCTSize - 1] of Double;

  function FromCpn(x, y: Integer): Integer; inline;
  var
    yy, uu, vv: TFloat;
  begin
    yy := CpnPixels[0, y, x];
    uu := CpnPixels[1, y, x];
    vv := CpnPixels[2, y, x];

    if UseLAB then
      Result := LABToRGB(yy, uu, vv)
    else
      Result := YUVToRGB(yy, uu, vv, cDCTScale);
  end;

begin
  Assert(not (Mode in [pvsSpeDCT, pvsWeightedSpeDCT]), 'Special DCT is non-inversible');

  pDCT := @LocalDCT[0];
  pSnake := @FDCTSnake[0];
  for cpn := 0 to ColorCpns - 1 do
    for v := 0 to cTileWidth - 1 do
      for u := 0 to cTileWidth - 1 do
      begin
        pDCT^ := DCT[pSnake^];
        Inc(pDCT);
        Inc(pSnake);
      end;

  pLut := @FInvDCTLutDouble[Mode, 0];
  for cpn := 0 to ColorCpns - 1 do
  begin
    pCpn := @CpnPixels[cpn, 0, 0];
    for y := 0 to cTileWidth - 1 do
      for x := 0 to cTileWidth - 1 do
      begin
        pCpn^ := specialize DCTInner<PDouble>(@LocalDCT[cpn * sqr(cTileWidth)], pLut, 1);
        Inc(pCpn);
        Inc(pLut, Sqr(cTileWidth));
      end;
  end;

  for y := 0 to (cTileWidth - 1) do
    for x := 0 to (cTileWidth - 1) do
      ATile.RGBPixels[y, x] := FromCpn(x, y);
end;

procedure TTilingEncoder.ComputePalTilePsyVisFeatures(APalPixels: PByte; AFeatures: PDouble);
var
  iPx, iModa: Integer;
  CpnPixels: array[0 .. Sqr(cTileWidth) - 1] of Double;
  Line: TParallelMiniBatchKMeans.TDCTFloatVector;
begin
  for iModa := 0 to FPaletteSize - 1 do
  begin
    for iPx := 0 to Sqr(cTileWidth) - 1 do
      CpnPixels[iPx] := IfThen(APalPixels[iPx] = iModa, -Low(ShortInt));

    specialize WaveletGS<Double, PDouble>(@CpnPixels[0], @Line[iModa * Sqr(cTileWidth)], cTileWidth, cTileWidth, cTileWidthBits - 1);
  end;

  for iPx := 0 to Sqr(cTileWidth) - 1 do
    for iModa := 0 to FPaletteSize - 1 do
      AFeatures[iPx * FPaletteSize + iModa] := Line[iModa * Sqr(cTileWidth) + iPx];
end;

// from https://lists.freepascal.org/pipermail/fpc-announce/2006-September/000508.html
generic procedure TTilingEncoder.WaveletGS<T, PT>(Data: PT; Output: PT; dx, dy, depth: cardinal);
var
  x, y: longint;
  offset: cardinal;
  factor: T;
  tempX: array[0 .. sqr(cTileWidth) - 1] of T;
  tempY: array[0 .. sqr(cTileWidth) - 1] of T;
begin
  FillChar(tempX[0], SizeOf(tempX), 0);
  FillChar(tempY[0], SizeOf(tempY), 0);

  factor:=(1.0 / sqrt(2.0)); //Normalized Haar

  for y:=0 to dy - 1 do //Transform Rows
  begin
    offset := y * cTileWidth;
    for x := 0 to (dx div 2) - 1 do
    begin
      tempX[x + offset]             := (Data[x * 2 + offset] + Data[(x * 2 + 1) + offset]) * factor; //LOW-PASS
      tempX[(x + dx div 2) +offset] := (Data[x * 2 + offset] - Data[(x * 2 + 1) + offset]) * factor; //HIGH-PASS
    end;
  end;

  for x := 0 to dx - 1 do //Transform Columns
    for y := 0 to (dy div 2) - 1 do
    begin
      tempY[x +y * cTileWidth]              := (tempX[x +y * 2 * cTileWidth] + tempX[x +(y * 2 + 1) * cTileWidth]) * factor; //LOW-PASS
      tempY[x +(y + dy div 2) * cTileWidth] := (tempX[x +y * 2 * cTileWidth] - tempX[x +(y * 2 + 1) * cTileWidth]) * factor; //HIGH-PASS
    end;

  for y := 0 to dy - 1 do
    Move(tempY[y * cTileWidth], Output[y * cTileWidth], dx * sizeof(T)); //Copy to Wavelet

  if depth>0 then
    specialize waveletgs<T, PT>(Output, Output, dx div 2, dy div 2, depth - 1); //Repeat for SubDivisionDepth
end;

generic procedure TTilingEncoder.DeWaveletGS<T, PT>(wl: PT; pic: PT; dx, dy, depth: longint);
Var x,y : longint;
    tempX: array[0 .. sqr(cTileWidth) - 1] of T;
    tempY: array[0 .. sqr(cTileWidth) - 1] of T;
    offset,offsetm1,offsetp1 : longint;
    factor : T;
    dyoff,yhalf,yhalfoff,yhalfoff2,yhalfoff3 : longint;
BEGIN
 FillChar(tempX[0], SizeOf(tempX), 0);
 FillChar(tempY[0], SizeOf(tempY), 0);

 if depth>0 then specialize dewaveletgs<T, PT>(wl,wl,dx div 2,dy div 2,depth-1); //Repeat for SubDivisionDepth

 factor:=(1.0/sqrt(2.0)); //Normalized Haar

 ////

 yhalf:=(dy div 2)-1;
 dyoff:=(dy div 2)*cTileWidth;
 yhalfoff:=yhalf*cTileWidth;
 yhalfoff2:=(yhalf+(dy div 2))*cTileWidth;
 yhalfoff3:=yhalfoff*2 +cTileWidth;

 if (yhalf>0) then begin //The first and last pixel has to be done "normal"
  for x:=0 to dx-1 do begin
   tempy[x]     := (wl[x] + wl[x+dyoff])*factor; //LOW-PASS
   tempy[x+cTileWidth]:= (wl[x] - wl[x+dyoff])*factor; //HIGH-PASS

   tempy[x +yhalfoff*2]:= (wl[x +yhalfoff] + wl[x +yhalfoff2])*factor; //LOW-PASS
   tempy[x +yhalfoff3] := (wl[x +yhalfoff] - wl[x +yhalfoff2])*factor; //HIGH-PASS
  end;
 end else begin
  for x:=0 to dx-1 do begin
   tempy[x]     := (wl[x] + wl[x+dyoff])*factor; //LOW-PASS
   tempy[x+cTileWidth]:= (wl[x] - wl[x+dyoff])*factor; //HIGH-PASS
  end;
 end;

 //

 dyoff:=(dy div 2)*cTileWidth;
 yhalf:=(dy div 2)-2;

 if (yhalf>=1) then begin                  //More then 2 pixels in the row?
  //
  if (dy>=4) then begin                    //DY must be greater then 4 to make the faked algo look good.. else it must be done "normal"
  //
   for x:=0 to dx-1 do begin               //Inverse Transform Colums (fake: if (high-pass coefficient=0.0) and (surrounding high-pass coefficients=0.0) then interpolate between surrounding low-pass coefficients)
    offsetm1:=0;
    offset:=cTileWidth;
    offsetp1:=cTileWidth*2;

    for y:=1 to yhalf do begin
     if (wl[x +offset+dyoff]<>0.0) then begin //!UPDATED
      tempy[x +offset*2]       := (wl[x +offset] + wl[x +offset+dyoff])*factor; //LOW-PASS
      tempy[x +offset*2 +cTileWidth] := (wl[x +offset] - wl[x +offset+dyoff])*factor; //HIGH-PASS
     end else begin //!UPDATED
      if (wl[x +offsetm1 +dyoff]=0.0) and (wl[x +offsetp1]<>wl[x +offset]) and ((y=yhalf) or (wl[x +offsetp1]<>wl[x +offsetp1 +cTileWidth])) then tempy[x +offset*2]:=(wl[x +offset]*0.8 + wl[x +offsetm1]*0.2)*factor //LOW-PASS
       else tempy[x +offset*2]:=wl[x +offset]*factor;
      if (wl[x +offsetp1 +dyoff]=0.0) and (wl[x +offsetm1]<>wl[x +offset]) and ((y=1) or (wl[x +offsetm1]<>wl[x +offsetm1 -cTileWidth])) then tempy[x +offset*2 +cTileWidth]:=(wl[x +offset]*0.8 + wl[x +offsetp1]*0.2)*factor //HIGH-PASS
       else tempy[x +offset*2 +cTileWidth]:=wl[x +offset]*factor;
     end;

     inc(offsetm1,cTileWidth);
     inc(offset,cTileWidth);
     inc(offsetp1,cTileWidth);
    end;

   end;
  //
  end else //DY<4
  //
   for x:=0 to dx-1 do begin
    offset:=cTileWidth;
    for y:=1 to yhalf do begin
     tempy[x +offset*2]      := (wl[x +offset] + wl[x +offset +dyoff])*factor; //LOW-PASS
     tempy[x +offset*2+cTileWidth] := (wl[x +offset] - wl[x +offset +dyoff])*factor; //HIGH-PASS

     inc(offset,cTileWidth);
    end;
   end;
  //
 end;

 ////

 offset:=0;
 yhalf:=(dx div 2)-1;
 yhalfoff:=(yhalf+dx div 2);
 yhalfoff2:=yhalf*2+1;

 if (yhalf>0) then begin
  for y:=0 to dy-1 do begin //The first and last pixel has to be done "normal"
   tempx[offset]   :=(tempy[offset] + tempy[yhalf+1 +offset])*factor; //LOW-PASS
   tempx[offset+1] :=(tempy[offset] - tempy[yhalf+1 +offset])*factor; //HIGH-PASS

   tempx[yhalf*2 +offset]   :=(tempy[yhalf +offset] + tempy[yhalfoff +offset])*factor; //LOW-PASS
   tempx[yhalfoff2 +offset] :=(tempy[yhalf +offset] - tempy[yhalfoff +offset])*factor; //HIGH-PASS

   inc(offset,cTileWidth);
  end;
 end else begin
  for y:=0 to dy-1 do begin //The first and last pixel has to be done "normal"
   tempx[offset]   :=(tempy[offset] + tempy[yhalf+1 +offset])*factor; //LOW-PASS
   tempx[offset+1] :=(tempy[offset] - tempy[yhalf+1 +offset])*factor; //HIGH-PASS

   inc(offset,cTileWidth);
  end;
 end;

 //

 dyoff:=(dx div 2);
 yhalf:=(dx div 2)-2;

 if (yhalf>=1) then begin

  if (dx>=4) then begin

   offset:=0;
   for y:=0 to dy-1 do begin               //Inverse Transform Rows (fake: if (high-pass coefficient=0.0) and (surrounding high-pass coefficients=0.0) then interpolate between surrounding low-pass coefficients)
    for x:=1 to yhalf do
     if (tempy[x +dyoff +offset]<>0.0) then begin //!UPDATED
      tempx[x*2 +offset]   :=(tempy[x +offset] + tempy[x +dyoff +offset])*factor; //LOW-PASS
      tempx[x*2+1 +offset] :=(tempy[x +offset] - tempy[x +dyoff +offset])*factor; //HIGH-PASS
     end else begin //!UPDATED
      if (tempy[x-1+dyoff +offset]=0.0) and (tempy[x+1 +offset]<>tempy[x +offset]) and ((x=yhalf) or (tempy[x+1 +offset]<>tempy[x+2 +offset])) then tempx[x*2 +offset]:=(tempy[x +offset]*0.8 + tempy[x-1 +offset]*0.2)*factor //LOW-PASS
       else tempx[x*2 +offset]:=tempy[x +offset]*factor;
      if (tempy[x+1+dyoff +offset]=0.0) and (tempy[x-1 +offset]<>tempy[x +offset]) and ((x=1) or (tempy[x-1 +offset]<>tempy[x-2 +offset])) then tempx[x*2+1 +offset]:=(tempy[x +offset]*0.8 + tempy[x+1 +offset]*0.2)*factor //HIGH-PASS
       else tempx[x*2+1 +offset]:=tempy[x +offset]*factor;
     end;
    inc(offset,cTileWidth);
   end;

  end else begin //DX<4

   offset:=0;
   for y:=0 to dy-1 do begin               //Inverse Transform Rows (fake: if (high-pass coefficient=0.0) and (surrounding high-pass coefficients=0.0) then interpolate between surrounding low-pass coefficients)
    for x:=1 to yhalf do begin
     tempx[x*2 +offset]   := (tempy[x +offset] + tempy[x +dyoff +offset])*factor; //LOW-PASS
     tempx[x*2+1 +offset] := (tempy[x +offset] - tempy[x +dyoff +offset])*factor; //HIGH-PASS
    end;
    inc(offset,cTileWidth);
   end;

  end;

 end;

 ////

 for y:=0 to dy-1 do
  move(tempx[y*cTileWidth],pic[y*cTileWidth],dx*sizeof(T)); //Copy to Pic
END;

class procedure TTilingEncoder.VMirrorTile(var ATile: TTile; APalOnly: Boolean);
var
  j, i: Integer;
  v, sv: Integer;
begin
  // hardcode vertical mirror into the tile

  for j := 0 to cTileWidth div 2 - 1  do
    for i := 0 to cTileWidth - 1 do
    begin
      if ATile.HasPalPixels then
      begin
        v := ATile.PalPixels[j, i];
        sv := ATile.PalPixels[cTileWidth - 1 - j, i];
        ATile.PalPixels[j, i] := sv;
        ATile.PalPixels[cTileWidth - 1 - j, i] := v;
      end;

      if ATile.HasRGBPixels and not APalOnly then
      begin
        v := ATile.RGBPixels[j, i];
        sv := ATile.RGBPixels[cTileWidth - 1 - j, i];
        ATile.RGBPixels[j, i] := sv;
        ATile.RGBPixels[cTileWidth - 1 - j, i] := v;
      end;
    end;
end;

class procedure TTilingEncoder.HMirrorTile(var ATile: TTile; APalOnly: Boolean);
var
  i, j: Integer;
  v, sv: Integer;
begin
  // hardcode horizontal mirror into the tile

  for j := 0 to cTileWidth - 1 do
    for i := 0 to cTileWidth div 2 - 1  do
    begin
      if ATile.HasPalPixels then
      begin
        v := ATile.PalPixels[j, i];
        sv := ATile.PalPixels[j, cTileWidth - 1 - i];
        ATile.PalPixels[j, i] := sv;
        ATile.PalPixels[j, cTileWidth - 1 - i] := v;
      end;

      if ATile.HasRGBPixels and not APalOnly then
      begin
        v := ATile.RGBPixels[j, i];
        sv := ATile.RGBPixels[j, cTileWidth - 1 - i];
        ATile.RGBPixels[j, i] := sv;
        ATile.RGBPixels[j, cTileWidth - 1 - i] := v;
      end;
    end;
end;

procedure DoLoadFFMPEGFrame(AIndex, AWidth, AHeight:Integer; AFrameData: PInteger; AUserParameter: Pointer);
var
  Encoder: TTilingEncoder;
  frmIdx: Integer;
begin
  Encoder := TTilingEncoder(AUserParameter);
  frmIdx := AIndex - Encoder.FStartFrame;

  Encoder.FFrames[frmIdx].LoadFromImage(AWidth, AHeight, AFrameData);
end;

procedure TTilingEncoder.LoadInputVideo;
var
  i: Integer;
  FFMPEG: TFFMPEG;
  PNG: TPortableNetworkGraphic;
  frmIdx: Integer;
begin
  if FileExists(FLoadedInputPath) then
  begin
    FFMPEG := FFMPEG_Open(FLoadedInputPath, FScaling, True);
    try
      FFMPEG_LoadFrames(FFMPEG, FStartFrame, Length(FFrames), @DoLoadFFMPEGFrame, Self);
    finally
      FFMPEG_Close(FFMPEG);
    end;
  end
  else
  begin
    PNG := TPortableNetworkGraphic.Create;
    try
      PNG.PixelFormat:=pf32bit;
      for frmIdx := 0 to High(FFrames) do
      begin
        PNG.LoadFromFile(Format(FLoadedInputPath, [frmIdx + FStartFrame]));
        FFrames[frmIdx].LoadFromImage(PNG.RawImage.Description.Width, PNG.RawImage.Description.Height, PInteger(PNG.RawImage.Data));
      end;
    finally
      PNG.Free;
    end;
  end;

  // wait LoadFromImageFinishedEvent (ensures all frames processed) (MaxThreadCount concurent threads is already ensured)

  for i := max(0, Length(FFrames) - MaxThreadCount) to High(FFrames) do
    WaitForSingleObject(FFrames[i].LoadFromImageFinishedEvent, INFINITE);
end;

procedure TTilingEncoder.FindKeyFrames(AManualMode: Boolean);
var
  frmIdx, kfIdx, iKFCut, lastKFIdx, kfCutCnt, prevLastFrame: Integer;
  KF, KFCut: TKeyFrame;
  kfMaxlen: Double;
  correl: TFloat;
  kfReason: TKeyFrameReason;
  sfr, efr: Integer;
begin
  // find keyframes

  SetLength(FKeyFrames, Length(FFrames));
  kfIdx := 0;
  lastKFIdx := Low(Integer);
  for frmIdx := 0 to High(FFrames) do
  begin
    correl := FFrames[frmIdx].InterframeCorrelation;

    //writeln(frmIdx:8,correl:8:3,dist:12:3);

    kfReason := kfrNone;
    if AManualMode then
    begin
      if FileExists(Format(ChangeFileExt(FLoadedInputPath, '.kf'), [frmIdx + StartFrame])) or (frmIdx = 0) then
        kfReason := kfrManual;
    end
    else
    begin
      if (kfReason = kfrNone) and (frmIdx = 0) then
        kfReason := kfrManual;

      if (kfReason = kfrNone) and (correl < FShotTransCorrelLoThres) then
        kfReason := kfrDecorrelation;

      if (frmIdx - lastKFIdx) < (FShotTransMinSecondsPerKF * FFramesPerSecond) then
        kfReason := kfrNone;
    end;

    if kfReason <> kfrNone then
    begin
      FKeyFrames[kfIdx] := TKeyFrame.Create(Self, kfIdx, 0, 0);
      FKeyFrames[kfIdx].Reason := kfReason;

      Inc(kfIdx);

      lastKFIdx := frmIdx;
    end;

    FFrames[frmIdx].PKeyFrame := FKeyFrames[kfIdx - 1];
  end;

  SetLength(FKeyFrames, kfIdx);

  kfMaxlen := Ceil(FShotTransMaxSecondsPerKF * FFramesPerSecond);
  kfIdx := 0;
  while kfIdx < Length(FKeyFrames) do
  begin
    KF := FKeyFrames[kfIdx];

    sfr := High(Integer);
    efr := Low(Integer);

    for frmIdx := 0 to High(FFrames) do
      if FFrames[frmIdx].PKeyFrame = KF then
      begin
        sfr := Min(sfr, frmIdx);
        efr := Max(efr, frmIdx);
      end;

    KF.Index := kfIdx;
    KF.StartFrame := sfr;
    KF.EndFrame := efr;
    KF.FrameCount := efr - sfr + 1;

    if KF.FrameCount > kfMaxlen then
    begin
      kfCutCnt := Ceil(KF.FrameCount / kfMaxlen) - 1;

      SetLength(FKeyFrames, Length(FKeyFrames) + kfCutCnt);
      for iKFCut := High(FKeyFrames) downto kfIdx + kfCutCnt do
      begin
        FKeyFrames[iKFCut] := FKeyFrames[iKFCut - kfCutCnt];
        FKeyFrames[iKFCut].Index := iKFCut;
      end;

      for iKFCut := 0 to kfCutCnt - 1 do
      begin
        KFCut := TKeyFrame.Create(Self, kfIdx, KF.StartFrame + KF.FrameCount * iKFCut div (kfCutCnt + 1), KF.StartFrame + KF.FrameCount * (iKFCut + 1) div (kfCutCnt + 1) - 1);
        KFCut.Reason := kfrLength;

        for frmIdx := KFCut.StartFrame to KFCut.EndFrame do
          FFrames[frmIdx].PKeyFrame := KFCut;

        FKeyFrames[kfIdx] := KFCut;
        Inc(kfIdx);
      end;

      KF.FrameCount -= KF.FrameCount * kfCutCnt div (kfCutCnt + 1);
      KF.StartFrame := KF.EndFrame - (KF.FrameCount - 1);
    end;

    Inc(kfIdx);
  end;

  KF := nil;
  prevLastFrame := -1;
  for kfIdx := 0 to High(FKeyFrames) do
  begin
    KF := FKeyFrames[kfIdx];
    WriteLn('KF: ', KF.StartFrame:8, ' (', KF.Index:3, ') FCnt: ', KF.FrameCount:3, ' Reason: ', Copy(GetEnumName(TypeInfo(TKeyFrameReason), Ord(KF.Reason)), 4));
    Assert(KF.Index = kfIdx);
    Assert(KF.StartFrame = prevLastFrame + 1);
    Assert(KF.EndFrame = KF.StartFrame + KF.FrameCount - 1);
    for frmIdx := KF.StartFrame to KF.EndFrame do
      Assert(FFrames[frmIdx].PKeyFrame = KF);
    prevLastFrame := KF.EndFrame;
  end;
  Assert(not Assigned(KF) or (KF.EndFrame = High(FFrames)));
end;

type
  TMinimizeOPData = record
    CurKFIdx: Integer;
    CurPalIdx: Integer;
    MeanR, MeanG, MeanB: Int64;
    PalR, PalG, PalB: array[0 .. Sqr(cTileWidth) - 1] of Int64;
    InnerPerm: TIndexWeightList;
    NewPal: TIntegerDynArray3;
  end;


function ComparePerms(const Item1,Item2:PIndexWeight):Integer;
begin
  Result := CompareValue(Item1^.Weight * 1000.0 + Item1^.Index, Item2^.Weight * 1000.0 + Item2^.Index);
end;

function TTilingEncoder.MinimizeOP(const x: TDoubleDynArray; data: Pointer): Double;
var
  PData: ^TMinimizeOPData absolute data;
  StdDevR, StdDevG, StdDevB: UInt64;
  colIdx, col: Integer;
  r, g, b: Byte;
begin
  // from rank to palette

  PData^.InnerPerm[0]^.Index := 0;
  PData^.InnerPerm[0]^.Weight := 0.0;
  for colIdx := 1 to FPaletteSize - 1 do
  begin
    PData^.InnerPerm[colIdx]^.Index := colIdx;
    PData^.InnerPerm[colIdx]^.Weight := x[colIdx - 1];
  end;

  PData^.InnerPerm.Sort(@ComparePerms);

  // try to maximize accumulated palette standard deviation
  // rationale: the less samey it is, the better the colors pair with each other across palette

  StdDevR := 0;
  StdDevG := 0;
  StdDevB := 0;
  for colIdx := 0 to FPaletteSize - 1 do
  begin
    col := FKeyFrames[PData^.CurKFIdx].Palettes[PData^.CurPalIdx].PaletteRGB[PData^.InnerPerm[colIdx]^.Index];
    FromRGB(col, r, g, b);

    PData^.NewPal[PData^.CurKFIdx, PData^.CurPalIdx, colIdx] := col;

    StdDevR += Sqr(PData^.PalR[colIdx] + r - PData^.MeanR);
    StdDevG += Sqr(PData^.PalG[colIdx] + g - PData^.MeanG);
    StdDevB += Sqr(PData^.PalB[colIdx] + b - PData^.MeanB);
  end;

  Result := (cRedMul * Sqrt(StdDevR / FPaletteSize) +
             cGreenMul * Sqrt(StdDevG / FPaletteSize) +
             cBlueMul * Sqrt(StdDevB / FPaletteSize)) / cLumaDiv;

  Result := -Result;
end;

procedure TTilingEncoder.OptimizePalettes;
var
  f: TDoubleDynArray;
  MeanR, MeanG, MeanB: Int64;
  NewPal: TIntegerDynArray3;

  procedure DoPal(AIndex: PtrInt; AData: Pointer);
  var
    Data: TMinimizeOPData;
    x: TDoubleDynArray;
    kfIdx, palIdx, colIdx: Integer;
    iw: PIndexWeight;
    r, g, b: Byte;
  begin
    SetLength(x, FPaletteSize - 1);
    for colIdx := 1 to FPaletteSize - 1 do
      x[colIdx - 1] := colIdx;

    Data.MeanR := MeanR;
    Data.MeanG := MeanG;
    Data.MeanB := MeanB;
    Data.NewPal := NewPal;

    DivMod(AIndex, FPaletteCountSetting, Data.CurKFIdx, Data.CurPalIdx);

    Data.InnerPerm := TIndexWeightList.Create;
    for colIdx := 0 to FPaletteSize - 1 do
    begin
      New(iw);
      Data.InnerPerm.Add(iw);
    end;
    try

    // accumulate the whole palette except the one that will be permutated

    FillQWord(Data.PalR[0], FPaletteSize, 0);
    FillQWord(Data.PalG[0], FPaletteSize, 0);
    FillQWord(Data.PalB[0], FPaletteSize, 0);

    for kfIdx := 0 to High(FKeyFrames) do
      for palIdx := 0 to FPaletteCountSetting - 1 do
        if (kfIdx <> Data.CurKFIdx) or (palIdx <> Data.CurPalIdx) then
        begin
          for colIdx := 0 to FPaletteSize - 1 do
          begin
            FromRGB(FKeyFrames[kfIdx].Palettes[palIdx].PaletteRGB[colIdx], r, g, b);

            Data.PalR[colIdx] += r;
            Data.PalG[colIdx] += g;
            Data.PalB[colIdx] += b;
          end;
        end;

    // use Powell's method to try permutations in the current palette

    PowellMinimize(@MinimizeOP, x, FPaletteSize * cInvPhi, 0.0, 0.0, MaxInt, @Data);

    f[AIndex] := -MinimizeOP(x, @Data);

    finally
      for colIdx := 0 to FPaletteSize - 1 do
        Dispose(Data.InnerPerm[colIdx]);
      Data.InnerPerm.Free;
    end;
  end;

var
  kfIdx, palIdx, colIdx, iteration: Integer;
  fSum, prevFSum: Double;
  r, g, b: Byte;
  MTPool: TMTPool;
begin
  SetLength(f, Length(FKeyFrames) * FPaletteCountSetting);
  SetLength(NewPal, Length(FKeyFrames), FPaletteCountSetting, FPaletteSize);

  // mean of all palette colors

  MeanR := 0;
  MeanG := 0;
  MeanB := 0;

  for kfIdx := 0 to High(FKeyFrames) do
    for palIdx := 0 to FPaletteCountSetting - 1 do
      for colIdx := 0 to FPaletteSize - 1 do
      begin
        FromRGB(FKeyFrames[kfIdx].Palettes[palIdx].PaletteRGB[colIdx], r, g, b);

        MeanR += r;
        MeanG += g;
        MeanB += b;
      end;

  MeanR := MeanR div FPaletteSize;
  MeanG := MeanG div FPaletteSize;
  MeanB := MeanB div FPaletteSize;

  iteration := 0;
  prevFSum := 0;
  fSum := 0;

  // stepwise algorithm (each palette being optimized alone, needs iterations to attain global optimum)

  MTPool := TMTPool.Create(MaxThreadCount);
  try
    repeat
      prevFSum := max(fSum, prevFSum);
      Inc(iteration);

      MTPool.DoLocalProc(@DoPal, 0, Length(FKeyFrames) * FPaletteCountSetting - 1);

      fSum := 0;
      for kfIdx := 0 to High(FKeyFrames) do
        for palIdx := 0 to FPaletteCountSetting - 1 do
        begin
          fSum += f[kfIdx * FPaletteCountSetting + palIdx];

          for colIdx := 0 to FPaletteSize - 1 do
            FKeyFrames[kfIdx].Palettes[palIdx].PaletteRGB[colIdx] := NewPal[kfIdx, palIdx, colIdx];
        end;
      fSum /= Length(FKeyFrames) * FPaletteCountSetting;

      //WriteLn(iteration:4,fSum:16:3);

    until fSum <= prevFSum;
  finally
    MTPool.Free;
  end;

  WriteLn('OptimizePalettes: ', iteration, ' iterations');
end;

procedure TTilingEncoder.ClearAll(AKeepFrames: Boolean);
var
  i: Integer;
begin
  if not AKeepFrames then
  begin
    for i := 0 to High(FFrames) do
      FFrames[i].Free;
    SetLength(FFrames, 0);
  end;

  for i := 0 to High(FKeyFrames) do
    FKeyFrames[i].Free;
  SetLength(FKeyFrames, 0);

  FreeAndNil(FRenderFrameBuffer);

  TTile.Array1DDispose(FTiles);

  FRenderOutputDirty := True;
end;

procedure TTilingEncoder.RenderFrame(AFrameIndex: Integer; APage: TRenderPage);
const
  CDummyTilesColor = $303030;
  CDrawPredictBaseLuma = $d0;

  procedure DrawRGBTile(const ABuffer: TIntegerDynArray2; const APal: TIntegerDynArray; ATilePtr: PTile; ASY, ASX: Integer; AHmirror, AVmirror, AForceActive: Boolean);
  var
    col, tx, ty, txm, tym: Integer;
    colIdx: Byte;
    psl: PInteger;
  begin
    for ty := 0 to cTileWidth - 1 do
    begin
      psl := @ABuffer[(ASY shl cTileWidthBits) + ty, ASX shl cTileWidthBits];

      tym := ty;
      if AVmirror then tym := cTileWidth - 1 - tym;

      for tx := 0 to cTileWidth - 1 do
      begin
        txm := tx;
        if AHmirror then txm := cTileWidth - 1 - txm;

        col := $ff00ff;
        if ATilePtr^.Active or AForceActive then
        begin
          if Assigned(APal) then
          begin
            if ATilePtr^.HasPalPixels then
            begin
              colIdx := ATilePtr^.PalPixels[tym, txm];
              if colIdx < Length(APal) then
                col := APal[colIdx];
            end;
          end
          else
          begin
            if ATilePtr^.HasRGBPixels then
              col := ATilePtr^.RGBPixels[tym, txm];
          end;
        end;

        psl^ := col;
        Inc(psl);
      end;
    end;
  end;

  procedure DrawPalTile(const ABuffer: TByteDynArray2; ATilePtr: PTile; ASY, ASX: Integer; AHmirror, AVmirror, AForceActive: Boolean);
  var
    tx, ty, txm, tym: Integer;
    col: Byte;
    psl: PByte;
  begin
    for ty := 0 to cTileWidth - 1 do
    begin
      psl := @ABuffer[(ASY shl cTileWidthBits) + ty, ASX shl cTileWidthBits];

      tym := ty;
      if AVmirror then tym := cTileWidth - 1 - tym;

      for tx := 0 to cTileWidth - 1 do
      begin
        txm := tx;
        if AHmirror then txm := cTileWidth - 1 - txm;

        col := High(Byte);
        if ATilePtr^.Active or AForceActive then
        begin
          if ATilePtr^.HasPalPixels then
            col := ATilePtr^.PalPixels[tym, txm];
        end;

        psl^ := col;
        Inc(psl);
      end;
    end;
  end;

  procedure DrawDummyRGBTile(const ABuffer: TIntegerDynArray2; ASY, ASX: Integer; AColor: Integer = CDummyTilesColor);
  const
    cTileData: array[0..7] of Byte = ($81, $42, $24, $18, $18, $24, $42, $81);
  var
    d: Byte;
    tx, ty: Integer;
    psl: PInteger;
  begin
    for ty := 0 to cTileWidth - 1 do
    begin
      psl := @ABuffer[(ASY shl cTileWidthBits) + ty, ASX shl cTileWidthBits];
      d := cTileData[ty];

      for tx := 0 to cTileWidth - 1 do
      begin
        psl^ := IfThen(d and 1 <> 0, AColor, $000000);
        Inc(psl);
        d := d shr 1;
      end;
    end;
  end;

  procedure DrawDummyPalTile(const ABuffer: TByteDynArray2; ASY, ASX: Integer; AColor: Byte = High(Byte));
  const
    cTileData: array[0..7] of Byte = ($81, $42, $24, $18, $18, $24, $42, $81);
  var
    d: Byte;
    tx, ty: Integer;
    psl: PByte;
  begin
    for ty := 0 to cTileWidth - 1 do
    begin
      psl := @ABuffer[(ASY shl cTileWidthBits) + ty, ASX shl cTileWidthBits];
      d := cTileData[ty];

      for tx := 0 to cTileWidth - 1 do
      begin
        psl^ := IfThen(d and 1 <> 0, AColor, $000000);
        Inc(psl);
        d := d shr 1;
      end;
    end;
  end;

  procedure BlitBuffer(const ABuffer: TIntegerDynArray2; ABitmap: PInteger; ASY, ASX, ABitmapStride: Integer);
  var
    by, bx, col: Integer;
    r, g, b: Byte;
    pi, po: PInteger;
  begin
    for by := 0 to High(ABuffer) do
    begin
      pi := @ABuffer[by, 0];
      po := @ABitmap[((ASY shl cTileWidthBits) + by) * ABitmapStride + (ASX shl cTileWidthBits)];

      if FRenderUseGamma then
      begin
        for bx := 0 to High(ABuffer[0]) do
        begin
          col := pi^;

          FromRGB(col, r, g, b);
          r := round(GammaCorrect(1, r) * 255.0);
          g := round(GammaCorrect(1, g) * 255.0);
          b := round(GammaCorrect(1, b) * 255.0);
          col := ToRGB(b, g, r);

          po^ := col;
          Inc(pi);
          Inc(po);
        end;
      end
      else
      begin
        for bx := 0 to High(ABuffer[0]) do
        begin
          po^ := SwapRB(pi^);
          Inc(pi);
          Inc(po);
        end;
      end;
    end;
  end;

  procedure BlitPalBuffer(Frame: TFrame; const ABuffer: TByteDynArray2; ABitmap: PInteger; ABitmapStride: Integer);
  var
    by, bx, col: Integer;
    r, g, b, idx: Byte;
    pi: PByte;
    po: PInteger;
    pal: TIntegerDynArray;
    TMI: PTileMapItem;
  begin
    for by := 0 to High(ABuffer) do
    begin
      pi := @ABuffer[by, 0];
      po := @ABitmap[by * ABitmapStride];

      for bx := 0 to High(ABuffer[0]) do
      begin
        pal := nil;
        if FRenderOutputDithered then
          if FRenderPaletteIndex < 0 then
          begin
            TMI := @Frame.TileMap[by shr cTileWidthBits, bx shr cTileWidthBits];
            if TMI^.PalIdx >= 0 then
              pal := Frame.PKeyFrame.Palettes[TMI^.PalIdx].PaletteRGB;
          end
          else
          begin
            pal := Frame.PKeyFrame.Palettes[FRenderPaletteIndex].PaletteRGB;
          end;

        idx := pi^;
        col := $ff00ff;
        if idx < Length(pal) then
          col := pal[idx];

        if FRenderUseGamma then
        begin
          FromRGB(col, r, g, b);
          r := round(GammaCorrect(1, r) * 255.0);
          g := round(GammaCorrect(1, g) * 255.0);
          b := round(GammaCorrect(1, b) * 255.0);
          col := ToRGB(r, g, b);
        end;

        po^ := SwapRB(col);
        Inc(pi);
        Inc(po);
      end;
    end;
  end;

var
  sx, sy, globalTileCount, col, off, siz: Integer;
  hmir, vmir, doRender: Boolean;
  tidx: Int64;
  psnrCml: Double;
  pFB: PInteger;
  TempTile, tilePtr: PTile;
  TempBuf: TIntegerDynArray2;
  TMI: PTileMapItem;
  Frame: TFrame;
  pal: TIntegerDynArray;
  canvas: TCanvas;
begin
  if (APage = rpInput) and (Length(FFrames) <= 0) then
  begin
    FInputBitmap.Canvas.Brush.Color := clBlack;
    FInputBitmap.Canvas.Brush.Style := bsSolid;
    FInputBitmap.Canvas.FillRect(FInputBitmap.Canvas.ClipRect);
    FInputBitmap.Canvas.Brush.Color := CDummyTilesColor;
    FInputBitmap.Canvas.Brush.Style := bsDiagCross;
    FInputBitmap.Canvas.FillRect(FInputBitmap.Canvas.ClipRect);
  end
  else if (APage = rpOutput) and (Length(FFrames) <= 0) then
  begin
    FOutputBitmap.Canvas.Brush.Color := clBlack;
    FOutputBitmap.Canvas.Brush.Style := bsSolid;
    FOutputBitmap.Canvas.FillRect(FOutputBitmap.Canvas.ClipRect);
    FOutputBitmap.Canvas.Brush.Color := CDummyTilesColor;
    FOutputBitmap.Canvas.Brush.Style := bsDiagCross;
    FOutputBitmap.Canvas.FillRect(FOutputBitmap.Canvas.ClipRect);
  end
  else if APage = rpTiles then
  begin
    FTilesBitmap.Canvas.Brush.Color := clAqua;
    FTilesBitmap.Canvas.Brush.Style := bsSolid;
    FTilesBitmap.Canvas.FillRect(FTilesBitmap.Canvas.ClipRect);
  end;

  if Length(FFrames) <= 0 then
    Exit;

  Frame := FFrames[AFrameIndex];

  if not Assigned(Frame) or not Assigned(Frame.PKeyFrame) then
    Exit;

  TempTile := TTile.New(False, True);
  SetLength(TempBuf, cTileWidth, cTileWidth);
  try

    // Global

    globalTileCount := GetTileCount(False);

    FRenderTitleText := Format('Global: %12d / Frame #%8d %s: %8d', [globalTileCount, Frame.Index, IfThen(Frame.PKeyFrame.StartFrame = Frame.Index, '[KF]', '    '), Frame.GetUsedTileCount]);

    // "Input" tab

    if APage = rpInput then
    begin
      FInputBitmap.BeginUpdate;
      Frame.AcquireFrameTiles;
      try
        pFB := PInteger(FInputBitmap.RawImage.Data);

        for sy := 0 to FTileMapHeight - 1 do
          for sx := 0 to FTileMapWidth - 1 do
          begin
            tilePtr := Frame.FrameTiles[sy * FTileMapWidth + sx];

            hmir := tilePtr^.HMirror_Initial;
            vmir := tilePtr^.VMirror_Initial;

            if not FRenderMirrored then
            begin
              hmir := False;
              vmir := False;
            end;

            doRender := True;
            pal := nil;
            if FRenderOutputDithered then
              if FRenderPaletteIndex < 0 then
              begin
                if InRange(tilePtr^.PalIdx, 0, High(Frame.PKeyFrame.Palettes)) then
                  pal := Frame.PKeyFrame.Palettes[tilePtr^.PalIdx].PaletteRGB;
              end
              else
              begin
                if tilePtr^.PalIdx = FRenderPaletteIndex then
                  pal := Frame.PKeyFrame.Palettes[FRenderPaletteIndex].PaletteRGB
                else
                  doRender := False;
              end;

            if doRender then
              DrawRGBTile(TempBuf, pal, tilePtr, 0, 0, hmir, vmir, True)
            else
              DrawDummyRGBTile(TempBuf, 0, 0);

            BlitBuffer(TempBuf, pFB, sy, sx, FInputBitmap.Width);
          end;
      finally
        FInputBitmap.EndUpdate;
        Frame.ReleaseFrameTiles;
      end;
    end;

    // "Output" tab

    if APage = rpOutput then
    begin
      if Frame.Index = FRenderOuptutFrameIndex + 1 then
        FRenderFrameBuffer.AdvanceFrame;

      FOutputBitmap.BeginUpdate;
      try
        pFB := PInteger(FOutputBitmap.RawImage.Data);

        for sy := 0 to FTileMapHeight - 1 do
          for sx := 0 to FTileMapWidth - 1 do
          begin
            TMI := @Frame.TileMap[sy, sx];

            pal := nil;
            if FRenderOutputDithered then
              if FRenderPaletteIndex < 0 then
              begin
                if not InRange(TMI^.PalIdx, 0, High(Frame.PKeyFrame.Palettes)) then
                begin
                  DrawDummyRGBTile(TempBuf, 0, 0);
                  DrawDummyPalTile(FRenderFrameBuffer.GetBuffer, sy, sx);
                  BlitBuffer(TempBuf, pFB, sy, sx, FOutputBitmap.Width);
                  Continue;
                end;
                pal := Frame.PKeyFrame.Palettes[TMI^.PalIdx].PaletteRGB;
              end
              else
              begin
                if FRenderPaletteIndex <> TMI^.PalIdx then
                begin
                  DrawDummyRGBTile(TempBuf, 0, 0);
                  DrawDummyPalTile(FRenderFrameBuffer.GetBuffer, sy, sx);
                  BlitBuffer(TempBuf, pFB, sy, sx, FOutputBitmap.Width);
                  Continue;
                end;
                pal := Frame.PKeyFrame.Palettes[FRenderPaletteIndex].PaletteRGB;
              end;

            if TMI^.IsPredicted then
            begin
              TempTile^.CopyPalPixels(
                FRenderFrameBuffer.GetBuffer(-TMI^.MotionBackBufferOffset),
                (sy shl cTileWidthBits) + TMI^.MotionY,
                (sx shl cTileWidthBits) + TMI^.MotionX);

              DrawRGBTile(TempBuf, pal, TempTile, 0, 0, False, False, True);
              DrawPalTile(FRenderFrameBuffer.GetBuffer, TempTile, sy, sx, False, False, True);
            end
            else if InRange(TMI^.TileIdx, 0, High(Tiles)) then
            begin
              tilePtr := FTiles[TMI^.TileIdx];

	            hmir := TMI^.HMirror;
	            vmir := TMI^.VMirror;

	            if not FRenderMirrored then
	            begin
	              hmir := False;
	              vmir := False;
	            end;

              DrawRGBTile(TempBuf, pal, tilePtr, 0, 0, hmir, vmir, False);
              DrawPalTile(FRenderFrameBuffer.GetBuffer, tilePtr, sy, sx, hmir, vmir, False);
            end
            else
            begin
              DrawDummyRGBTile(TempBuf, 0, 0);
              DrawDummyPalTile(FRenderFrameBuffer.GetBuffer, sy, sx);
            end;

            BlitBuffer(TempBuf, pFB, sy, sx, FOutputBitmap.Width);
          end;

      finally
        FOutputBitmap.EndUpdate;
      end;

      if not FRenderPredicted then
      begin
        canvas := FOutputBitmap.Canvas;

        canvas.Pen.Style := psSolid;
        canvas.Brush.Style := bsSolid;

        off := cTileWidth div 2;

        for sy := 0 to FTileMapHeight - 1 do
          for sx := 0 to FTileMapWidth - 1 do
          begin
            TMI := @Frame.TileMap[sy, sx];

            if TMI^.IsSmoothed then
            begin
              canvas.Brush.Color := clWhite;
              canvas.FrameRect(
                (sx shl cTileWidthBits) - 3 + off, (sy shl cTileWidthBits) - 3 + off,
                (sx shl cTileWidthBits) + 3 + off, (sy shl cTileWidthBits) + 3 + off);
            end
            else if TMI^.IsMotion then
            begin
              siz := Abs(TMI^.MotionX) + Abs(TMI^.MotionY);
              col := Max(0, CDrawPredictBaseLuma - siz);

              if TMI^.MotionBackBufferOffset > 1 then
                col := ToRGB(col, col, $ff)
              else
                col := ToRGB($ff, col, col);

              if siz = 0 then
              begin
                canvas.Brush.Color := col;
                canvas.FillRect(
                  (sx shl cTileWidthBits) - 1 + off, (sy shl cTileWidthBits) - 1 + off,
                  (sx shl cTileWidthBits) + 1 + off, (sy shl cTileWidthBits) + 1 + off);
              end
              else
              begin
                canvas.Pen.Color := col;
                canvas.Line(
                  (sx shl cTileWidthBits) + off, (sy shl cTileWidthBits) + off,
                  (sx shl cTileWidthBits) + TMI^.MotionX + off, (sy shl cTileWidthBits) + TMI^.MotionY + off);
              end;
            end;
          end;
      end;

      FRenderOutputDirty := False;
      FRenderOuptutFrameIndex := Frame.Index;
    end;

    // "Tiles" tab

    if APage = rpTiles then
    begin
      FTilesBitmap.BeginUpdate;
      try
        pFB := PInteger(FTilesBitmap.RawImage.Data);

        for sy := 0 to FTileMapHeight - 1 do
          for sx := 0 to FTileMapWidth - 1 do
          begin
            tidx := FTileMapWidth * sy + sx + FTileMapSize * FRenderTilePage;

            if InRange(tidx, 0, High(Tiles)) then
            begin
              tilePtr := Tiles[tidx];
              pal := nil;
              if FRenderOutputDithered and (Length(Frame.PKeyFrame.Palettes) > 0) then
                pal := Frame.PKeyFrame.Palettes[IfThen(FRenderPaletteIndex < 0, Max(0, tilePtr^.PalIdx), FRenderPaletteIndex)].PaletteRGB;

              hmir := tilePtr^.HMirror_Initial;
              vmir := tilePtr^.VMirror_Initial;

              if not FRenderMirrored then
              begin
                hmir := False;
                vmir := False;
              end;

              DrawRGBTile(TempBuf, pal, tilePtr, 0, 0, hmir, vmir, False);

              BlitBuffer(TempBuf, pFB, sy, sx, FTilesBitmap.Width);
            end;
          end;
      finally
        FTilesBitmap.EndUpdate;
      end;
    end;

    // PSNR indicator

    psnrCml := 0;
    for sy := 0 to FTileMapHeight - 1 do
      for sx := 0 to FTileMapWidth - 1 do
      begin
        TMI := @Frame.TileMap[sy, sx];
        psnrCml += EuclideanToPSNR(TMI^.Error);
      end;
    FRenderPsychoVisualQuality := psnrCml / FTileMapSize;

  finally
    TTile.Dispose(TempTile);
  end;
end;

procedure TTilingEncoder.Render;
var
  frmIdx, sf: Integer;
begin
  if not FRenderOutputDirty or (FRenderPage <> rpOutput) or not Assigned(FFrames) then
  begin
    RenderFrame(FRenderFrameIndex, FRenderPage)
  end
  else
  begin
    frmIdx := EnsureRange(FRenderFrameIndex, 0, High(FFrames));
    sf := FFrames[frmIdx].PKeyFrame.StartFrame;
    if (FRenderOuptutFrameIndex < FRenderFrameIndex) and InRange(FRenderOuptutFrameIndex, sf, FFrames[frmIdx].PKeyFrame.EndFrame) then
      sf := FRenderOuptutFrameIndex;
    for frmIdx := sf to frmIdx do
      RenderFrame(frmIdx, rpOutput);
  end;
end;


procedure TTilingEncoder.SaveSettings(ASettingsFileName: String);
var
  ini: TMemIniFile;
begin
  ini := TMemIniFile.Create(ASettingsFileName, []);
  try

    ini.WriteString('Load', 'InputFileName', InputFileName);
    ini.WriteString('Load', 'OutputFileName', OutputFileName);
    ini.WriteInteger('Load', 'StartFrame', StartFrame);
    ini.WriteInteger('Load', 'FrameCount', FrameCountSetting);
    ini.WriteInteger('Load', 'Cropping', Ord(Cropping));

    ini.WriteInteger('MotionPredict', 'MotionPredictRadius', MotionPredictRadius);
    ini.WriteInteger('MotionPredict', 'MotionPredictMaxBufferedFrames', MotionPredictMaxBufferedFrames);

    ini.WriteFloat('GlobalTiling', 'GlobalTilingQualityBasedTileCount', GlobalTilingQualityBasedTileCount);
    ini.WriteInteger('GlobalTiling', 'GlobalTilingTileCount', GlobalTilingTileCount);

    ini.WriteInteger('Dither', 'PaletteSize', PaletteSize);
    ini.WriteInteger('Dither', 'PaletteCount', PaletteCountSetting);
    ini.WriteInteger('Dither', 'DitheringMode', Ord(DitheringMode));
    ini.WriteBool('Dither', 'DitheringUseThomasKnoll', DitheringUseThomasKnoll);
    ini.WriteInteger('Dither', 'DitheringYliluoma2MixedColors', DitheringYliluoma2MixedColors);

    ini.WriteInteger('Misc', 'MaxThreadCount', MaxThreadCount);

    ini.WriteFloat('Load', 'ShotTransMaxSecondsPerKF', ShotTransMaxSecondsPerKF);
    ini.WriteFloat('Load', 'ShotTransMinSecondsPerKF', ShotTransMinSecondsPerKF);
    ini.WriteFloat('Load', 'ShotTransCorrelLoThres', ShotTransCorrelLoThres);

  finally
    ini.Free;
  end;
end;

procedure TTilingEncoder.LoadSettings(ASettingsFileName: String);
var
  ini: TMemIniFile;
  v: Integer;
begin
  ini := TMemIniFile.Create(ASettingsFileName, []);
  try
    LoadDefaultSettings;

    InputFileName := ini.ReadString('Load', 'InputFileName', InputFileName);
    OutputFileName := ini.ReadString('Load', 'OutputFileName', OutputFileName);
    StartFrame := ini.ReadInteger('Load', 'StartFrame', StartFrame);
    FrameCountSetting := ini.ReadInteger('Load', 'FrameCount', FrameCountSetting);
    v := ini.ReadInteger('Load', 'Cropping', Ord(Cropping));
    if v in [Ord(cmZoom), Ord(cmLetterbox), Ord(cmPanAndScan)] then
      Cropping := TCroppingMode(v);

    MotionPredictRadius := ini.ReadInteger('MotionPredict', 'MotionPredictRadius', MotionPredictRadius);
    MotionPredictMaxBufferedFrames := ini.ReadInteger('MotionPredict', 'MotionPredictMaxBufferedFrames', MotionPredictMaxBufferedFrames);

    GlobalTilingQualityBasedTileCount := ini.ReadFloat('GlobalTiling', 'GlobalTilingQualityBasedTileCount', GlobalTilingQualityBasedTileCount);
    GlobalTilingTileCount := ini.ReadInteger('GlobalTiling', 'GlobalTilingTileCount', GlobalTilingTileCount); // after GlobalTilingQualityBasedTileCount because has priority

    PaletteSize := ini.ReadInteger('Dither', 'PaletteSize', PaletteSize);
    PaletteCountSetting := ini.ReadInteger('Dither', 'PaletteCount', PaletteCountSetting);

    v := ini.ReadInteger('Dither', 'DitheringMode', Ord(DitheringMode));
    if v in [Ord(pvsDCT), Ord(pvsSpeDCT), Ord(pvsWeightedDCT), Ord(pvsWeightedSpeDCT)] then
      DitheringMode := TPsyVisMode(v);

    DitheringUseThomasKnoll := ini.ReadBool('Dither', 'DitheringUseThomasKnoll', DitheringUseThomasKnoll);
    DitheringYliluoma2MixedColors := ini.ReadInteger('Dither', 'DitheringYliluoma2MixedColors', DitheringYliluoma2MixedColors);

    MaxThreadCount := ini.ReadInteger('Misc', 'MaxThreadCount', MaxThreadCount);

    ShotTransMaxSecondsPerKF := ini.ReadFloat('Load', 'ShotTransMaxSecondsPerKF', ShotTransMaxSecondsPerKF);
    ShotTransMinSecondsPerKF := ini.ReadFloat('Load', 'ShotTransMinSecondsPerKF', ShotTransMinSecondsPerKF);
    ShotTransCorrelLoThres := ini.ReadFloat('Load', 'ShotTransCorrelLoThres', ShotTransCorrelLoThres);

  finally
    ini.Free;
  end;
end;

procedure TTilingEncoder.LoadDefaultSettings;
begin
  InputFileName := '';
  OutputFileName := '';
  StartFrame := 0;
  FrameCountSetting := 0;
  FCropping := cmPanAndScan;

{$ifdef DEBUG}
  MaxThreadCount := 1;
{$else}
  SetPriorityClass(GetCurrentProcess(), IDLE_PRIORITY_CLASS);
  MaxThreadCount := NumberOfProcessors;
{$endif}

  PaletteSize := cMDPaletteSize;
  PaletteCountSetting := cMDPaletteCount;

  MotionPredictRadius := 128;
  MotionPredictMaxBufferedFrames := 1;

  GlobalTilingQualityBasedTileCount := 10.0;
  GlobalTilingTileCount := 0; // after GlobalTilingQualityBasedTileCount because has priority

  DitheringMode := pvsWeightedSpeDCT;
  DitheringUseThomasKnoll := False;
  DitheringYliluoma2MixedColors := 4;

  ShotTransMaxSecondsPerKF := 5.0; // maximum seconds between keyframes
  ShotTransMinSecondsPerKF := 0.25; // minimum seconds between keyframes
  ShotTransCorrelLoThres := 0.75; // interframe pearson correlation low limit
end;

procedure TTilingEncoder.Test;
var
  TestVal: UInt64;

  procedure DoTest(Index: PtrInt; Data: Pointer);
  begin
    Assert(InRange(Index, 42, 1337));
    Assert(Assigned(Data));
    Assert(TestVal = CRandomSeed);
  end;

var
  i, j, k, rng: Integer;
  rr, gg, bb: Byte;
  l, a, b, y, u, v: TFloat;
  DCT: array [0..cTileDCTSize-1] of Double;
  T, T2: PTile;
  pool: TMTPool;
  km: TKModes;
  kmds: TByteDynArray2;
  kmw: TCardinalDynArray;
  kml: TIntegerDynArray;
  kmc: TByteDynArray2;
begin
  InitLuts;

  for i := 0 to 10000 do
  begin
    rng := RandomRange(0, (1 shl 24) - 1);
    FromRGB(rng, rr, gg, bb);

    RGBToLAB(rr, gg, bb, l, a, b);
    assert(rng = LABToRGB(l, a ,b), 'RGBToLAB/LABToRGB mismatch');

    RGBToYUV(rr, gg, bb, y, u, v, 1.0);
    assert(rng = YUVToRGB(y, u, v, 1.0), 'RGBToYUV/YUVToRGB mismatch');

    RGBToYUV(rr, gg, bb, y, u, v, 2.0);
    assert(rng = YUVToRGB(y, u, v, 2.0), 'RGBToYUV/YUVToRGB mismatch');

    RGBToYUV(rr, gg, bb, y, u, v, 1.0);
    RGBToYUV(rr, gg, bb, l, a, b, 2.0);
    assert((l <> y) or (a <> u) or (b <> v), 'RGBToYUV scale failure');

    if (rr <> 0) and (gg <> 0) and (bb <> 0) then
    begin
      RGBToYUV(rr, gg, bb, y, u, v, 1.0);
      assert(YUVToRGB(y, u, v, 1.0) <> YUVToRGB(y, u, v, 2.0), 'YUVToRGB scale failure');
    end;

    assert(SameValue(i, PSNRToEuclidean(EuclideanToPSNR(i)), PSNRToEuclidean(cBestPSNR - cPSNRPrecision)), 'EuclideanToPSNR/PSNRToEuclidean mismatch');
  end;

  T := TTile.New(True, False);
  T2 := TTile.New(True, False);

  for i := 0 to cTileWidth - 1 do
    for j := 0 to cTileWidth - 1 do
      T^.RGBPixels[i, j] := ToRGB(i*8, j * 32, i * j);

  ComputeTilePsyVisFeaturesDouble(T^, pvsDCT, False, False, False, False, cColorCpns, nil, @DCT[0]);
  ComputeInvTilePsyVisFeatures(@DCT[0], pvsDCT, False, cColorCpns, T2^);

  //for i := 0 to 7 do
  //  for j := 0 to 7 do
  //    write(IntToHex(T^.RGBPixels[i, j], 6), '  ');
  //WriteLn();
  //for i := 0 to 7 do
  //  for j := 0 to 7 do
  //    write(IntToHex(T2^.RGBPixels[i, j], 6), '  ');
  //WriteLn();

  Assert(CompareMem(T^.GetRGBPixelsPtr, T2^.GetRGBPixelsPtr, SizeOf(TRGBPixels)), 'DCT/InvDCT mismatch');

  ComputeTilePsyVisFeaturesDouble(T^, pvsWeightedDCT, False, False, False, False, cColorCpns, nil, @DCT[0]);
  ComputeInvTilePsyVisFeatures(@DCT[0], pvsWeightedDCT, False, cColorCpns, T2^);

  Assert(CompareMem(T^.GetRGBPixelsPtr, T2^.GetRGBPixelsPtr, SizeOf(TRGBPixels)), 'QWeighted DCT/InvDCT mismatch');

  ComputeTilePsyVisFeaturesDouble(T^, pvsPSNRHVS, False, False, False, False, cColorCpns, nil, @DCT[0]);
  ComputeInvTilePsyVisFeatures(@DCT[0], pvsPSNRHVS, False, cColorCpns, T2^);

  Assert(CompareMem(T^.GetRGBPixelsPtr, T2^.GetRGBPixelsPtr, SizeOf(TRGBPixels)), 'PSNRHVS/InvPSNRHVS mismatch');

  TTile.Dispose(T);
  TTile.Dispose(T2);

  for i := 0 to 1 do
  begin
    pool := TMTPool.Create(i * 42 + 1);
    try
      TestVal := CRandomSeed;
      pool.DoLocalProc(@DoTest, 42, 1337, Pointer(True));
    finally
      pool.Free;
    end;
  end;

  SetLength(kmds, 10);
  kmds[0] := [1, 0];
  kmds[1] := [1, 0];
  kmds[2] := [1, 0];
  kmds[3] := [2, 0];
  kmds[4] := [2, 0];
  kmds[5] := [2, 1];
  kmds[6] := [0, 1];
  kmds[7] := [0, 1];
  kmds[8] := [0, 1];
  kmds[9] := [0, 1];
  SetLength(kmds, 10, cKModesFeatureCount);

  km := TKModes.Create(1, -1, 0);
  try
    k := km.ComputeKModes(kmds, nil, 3, 0, 3, kml, kmc);

    //for i := 0 to High(kml) do
    //  Write(kml[i]:2);
    //WriteLn();

    Assert(k = 1, 'TKModes wrong number of iterations');
  finally
    km.Free;
  end;

  SetLength(kmds, 4);
  SetLength(kmw, 4);
  kmds[0] := [1, 0]; kmw[0] := 3;
  kmds[1] := [2, 0]; kmw[1] := 2;
  kmds[2] := [2, 1]; kmw[2] := 1;
  kmds[3] := [0, 1]; kmw[3] := 4;
  SetLength(kmds, 4, cKModesFeatureCount);

  km := TKModes.Create(1, -1, 0);
  try
    k := km.ComputeKModes(kmds, kmw, 3, 0, 3, kml, kmc);

    //for i := 0 to High(kml) do
    //  for j := 1 to kmw[i] do
    //    Write(kml[i]:2);
    //WriteLn();

    Assert(k = 1, 'TKModes wrong number of iterations');
  finally
    km.Free;
  end;
end;

procedure TTilingEncoder.ProgressRedraw(ASubStepIdx: Integer; AReason: String; AProgressStep: TEncoderStep;
 AThread: TThread);

  function GetStepLen: Integer;
  begin
    Result := cEncoderStepLen[FProgressStep];

    if Result < 0 then
      Result *= -Length(FFrames);
  end;

const
  cProgressMul = 100;
var
  curTime: Int64;
  ProgressPosition, ProgressStepPosition, ProgressMax: Integer;
  ProgressHourGlass: Boolean;
begin
  if not Assigned(AThread) then
    scalable_allocation_command(TBBMALLOC_CLEAN_ALL_BUFFERS, nil); // force the mem allocator to release unused memory

  FRenderOutputDirty := True;

  curTime := GetTickCount64;

  if (ASubStepIdx < 0) and (AProgressStep = esAll) then // reset
  begin
    FProgressStep := esAll;
    FProgressPrevTime := curTime;
    FProgressAllStartTime := curTime;
    FProgressProcessStartTime := curTime;
  end
  else if AProgressStep <> esAll then // new step?
  begin
    if ASubStepIdx = 0 then
    begin
      FProgressAllStartTime += curTime - FProgressPrevTime;
      FProgressProcessStartTime := curTime;
    end;
    FProgressStep := AProgressStep;
  end;

  ProgressMax := (Ord(High(TEncoderStep)) + 1) * cProgressMul;
  ProgressPosition := Ord(FProgressStep) * cProgressMul;

  ProgressStepPosition := 0;
  if ASubStepIdx >= 0 then
    ProgressStepPosition := iDivDef(ASubStepIdx * cProgressMul, GetStepLen, ProgressStepPosition);

  ProgressHourGlass := (AProgressStep <> esAll) and (ASubStepIdx < GetStepLen);

  if ASubStepIdx >= 0 then
  begin
    WriteLn('Step: ', Copy(GetEnumName(TypeInfo(TEncoderStep), Ord(FProgressStep)), 3), ' / ', ProgressStepPosition,
      #9'Time: ', FormatFloat('0.000', (curTime - FProgressProcessStartTime) / 1000),
      #9'All: ', FormatFloat('0.000', (curTime - FProgressAllStartTime) / 1000),
      IfThen(AReason <> '', ', Reason: '), AReason);
  end;
  FProgressPrevTime := curTime;

  // reset time for "named" substeps (ie. not by frame)
  if cEncoderStepLen[FProgressStep] >= 0 then
    FProgressProcessStartTime := curTime;

  EnterCriticalSection(FCS);
  try
    FProgressSyncPos := ProgressPosition + ProgressStepPosition;
    FProgressSyncMax := ProgressMax;
    FProgressSyncHG := ProgressHourGlass;

    if Assigned(AThread) then
      TThread.Queue(AThread, @SyncProgress)
    else
      SyncProgress;
  finally
    LeaveCriticalSection(FCS);
  end;
end;

procedure TTilingEncoder.SyncProgress;
begin
  if Assigned(FOnProgress) then
    FOnProgress(Self, FProgressSyncPos, FProgressSyncMax, FProgressSyncHG);
end;

procedure TTilingEncoder.PrepareReconstruct(AKFIdx: Integer);
var
  DS: PTilingDataset;

  procedure DoPsyV(AIndex: PtrInt; AData: Pointer);
  var
    palIdx, dsIdx: Integer;
    T: PTile;
    CpnPixels: TCpnPixels;
    pal: TIntegerDynArray;
  begin
    T := Tiles[AIndex];
    Assert(T^.Active);

    dsIdx := AIndex * PaletteCount;

    for palIdx := 0 to PaletteCount - 1 do
    begin
      pal := FKeyFrames[AKFIdx].Palettes[palIdx].PaletteRGB;

      ConvertToCpnPixels(T^, True, False, False, False, pal, CpnPixels);
      ComputeCpnPixelsPsyVisFeatures(CpnPixels, pvsPSNRHVS, cColorCpns, DS^.DatasetPtrs[dsIdx]);
      Inc(dsIdx);
    end;
  end;

var
  dsIdx: Integer;
  pDS: PDCTScalar;
begin
  // Compute psycho visual model for all tiles in their inital palettes

  DS := New(PTilingDataset);
  FillChar(DS^, SizeOf(TTilingDataset), 0);

  DS^.KNNSize := Length(FTiles) * PaletteCount;
  SetLength(DS^.Dataset, DS^.KNNSize * cTileDCTSize);
  SetLength(DS^.DatasetPtrs, DS^.KNNSize);

  pDS := @DS^.Dataset[0];
  for dsIdx := 0 to DS^.KNNSize - 1 do
  begin
    DS^.DatasetPtrs[dsIdx] := pDS;
    Inc(pDS, cTileDCTSize);
  end;

  TMTPool.DoStandaloneLocalProc(@DoPsyV, 0, High(FTiles), MaxThreadCount);

  // Build KNN

  DS^.ANN := ann_kdtree_short_create(@DS^.DatasetPtrs[0], DS^.KNNSize, cTileDCTSize, 8, ANN_KD_STD);

  // Dataset is ready

  FTilingDataset := DS;

  // init for LogPSNR

  FKeyFrames[AKFIdx].ReconstructPSNRCml := 0;
  FKeyFrames[AKFIdx].ReconstructFramesLeft := FKeyFrames[AKFIdx].FrameCount;
end;

procedure TTilingEncoder.FinishReconstruct;
begin
  if Length(FTilingDataset^.Dataset) > 0 then
    ann_kdtree_short_destroy(FTilingDataset^.ANN);
  FTilingDataset^.ANN := nil;
  SetLength(FTilingDataset^.Dataset, 0);
  Dispose(FTilingDataset);

  FTilingDataset := nil;
end;

procedure TTilingEncoder.ReindexTiles(OnRGBPixels: Boolean);
var
  IdxMap: TInt64DynArray;
  Frame: TFrame;

  procedure Remap(var ATidx: Integer);
  var
    tidx: Integer;
  begin
    tidx := ATidx;
    if tidx >= 0 then
    begin
      tidx := IdxMap[tidx];
      ATidx := tidx;
    end;
  end;

var
  frmIdx, sx, sy: Integer;
  pos, cnt, tidx: Int64;
  LocTiles: PTileDynArray;
  TMI: PTileMapItem;
begin
  cnt := 0;
  for tidx := 0 to High(Tiles) do
  begin
    Tiles[tidx]^.TmpIndex := tidx;
    if (Tiles[tidx]^.Active) and (Tiles[tidx]^.UseCount > 0) then
      Inc(cnt);
  end;

  if cnt <= 0 then
    Exit;

  // pack the global Tiles, removing inactive ones

  LocTiles := TTile.Array1DNew(cnt, True, True);
  pos := 0;
  for tidx := 0 to High(Tiles) do
    if (Tiles[tidx]^.Active) and (Tiles[tidx]^.UseCount > 0) then
    begin
      LocTiles[pos]^.CopyFrom(Tiles[tidx]^);
      Inc(pos);
    end;

  SetLength(IdxMap, Length(Tiles));
  FillQWord(IdxMap[0], Length(Tiles), QWord(-1));

  TTile.Array1DDispose(FTiles);
  FTiles := LocTiles;
  LocTiles := nil;

  // sort tiles

  QuickSort(Tiles[0], 0, High(Tiles), SizeOf(PTile), @CompareTileUseCountRev, Pointer(PtrInt(OnRGBPixels)));

  for tidx := 0 to High(Tiles) do
    IdxMap[Tiles[tidx]^.TmpIndex] := tidx;

  // point tilemap items on new tiles indexes

  for frmIdx := 0 to High(FFrames) do
  begin
    Frame := FFrames[frmIdx];
    for sy := 0 to FTileMapHeight - 1 do
      for sx := 0 to FTileMapWidth - 1 do
      begin
        TMI := @Frame.TileMap[sy, sx];

        Remap(TMI^.TileIdx);
      end;
  end;

  // cleanup

  for tIdx := 0 to High(FTiles) do
    FTiles[tIdx]^.TmpIndex := -1;

  WriteLn('ReindexTiles: ', Length(Tiles):12, ' / ', Length(FFrames) * FTileMapSize:12,  ' reindexed tiles, (', Length(Tiles) * 100.0 / (Length(FFrames) * FTileMapSize):4:3, '%)');
end;

function CompareTilePalIdxPalPixels(Item1, Item2:Pointer):Integer;
var
  t1, t2: PTile;
begin
  t1 := PTile(Item1);
  t2 := PTile(Item2);

  Result := CompareValue(t1^.PalIdx, t2^.PalIdx);
  if Result = 0 then
    Result := t1^.ComparePalPixelsTo(t2^);
end;

function CompareTileRGBPixels(Item1, Item2:Pointer):Integer;
var
  t1, t2: PTile;
begin
  t1 := PTile(Item1);
  t2 := PTile(Item2);
  Result := t1^.CompareRGBPixelsTo(t2^);
end;

procedure TTilingEncoder.MakeTilesUnique(OnRGBPixels: Boolean);
var
  sortIdx, pos, firstSameIdx: Int64;
  sortList: TFPList;
  sameIdx: TIntegerDynArray;

  procedure DoOneMerge;
  var
    j: Int64;
  begin
    if sortIdx - firstSameIdx >= 2 then
    begin
      for j := firstSameIdx to sortIdx - 1 do
        sameIdx[j - firstSameIdx] := PTile(sortList[j])^.TmpIndex;
      MergeTiles(sameIdx, sortIdx - firstSameIdx, sameIdx[0]);
    end;
    firstSameIdx := sortIdx;
  end;

var
  tIdx: Integer;
  PixelLSC: TListSortCompare;
begin
  PixelLSC := @CompareTilePalIdxPalPixels;
  if OnRGBPixels then
    PixelLSC := @CompareTileRGBPixels;

  InitMergeTiles;
  sortList := TFPList.Create;
  try

    // sort global tiles by palette indexes (L to R, T to B)

    SetLength(sameIdx, Length(FTiles));

    sortList.Count := Length(FTiles);
    pos := 0;
    for tIdx := 0 to High(FTiles) do
      if FTiles[tIdx]^.Active then
      begin
        sortList[pos] := FTiles[tIdx];
        PTile(sortList[pos])^.TmpIndex := tIdx;
        Inc(pos);
      end;
    sortList.Count := pos;

    sortList.Sort(PixelLSC);

    // merge exactly similar tiles (so, consecutive after prev code)

    firstSameIdx := 0;
    for sortIdx := 1 to sortList.Count - 1 do
      if PixelLSC(sortList[sortIdx - 1], sortList[sortIdx]) <> 0 then
        DoOneMerge;

    sortIdx := sortList.Count;
    DoOneMerge;

    // cleanup

    for tIdx := 0 to High(FTiles) do
      FTiles[tIdx]^.TmpIndex := -1;

  finally
    sortList.Free;
    FinishMergeTiles;
  end;
end;

procedure TTilingEncoder.MergeTiles(const TileIndexes: TIntegerDynArray; TileCount: Integer; BestTileIdx: Int64);
var
  i: Integer;
  tidx: Integer;
begin
  for i := 0 to TileCount - 1 do
  begin
    tidx := TileIndexes[i];

    if tidx = BestTileIdx then
      Continue;

    Inc(FTiles[BestTileIdx]^.UseCount, FTiles[tidx]^.UseCount);

    FTiles[tidx]^.Active := False;
    FTiles[tidx]^.UseCount := 0;
    FTiles[tidx]^.MergeIndex := BestTileIdx;

    FTiles[tidx]^.ClearPixels;
  end;
end;

procedure TTilingEncoder.InitMergeTiles;
var
  tidx: Int64;
begin
  for tidx := 0 to High(FTiles) do
    FTiles[tidx]^.MergeIndex := -1;
end;

procedure TTilingEncoder.FinishMergeTiles;
var
  sx, sy, frmIdx: Integer;
  tidx: Int64;
begin
  for frmIdx := 0 to High(FFrames) do
    for sy := 0 to (FTileMapHeight - 1) do
      for sx := 0 to (FTileMapWidth - 1) do
      begin
        tidx := FFrames[frmIdx].TileMap[sy, sx].TileIdx;
        if tidx >= 0 then
        begin
          tidx := FTiles[tidx]^.MergeIndex;
          if tidx >= 0 then
            FFrames[frmIdx].TileMap[sy, sx].TileIdx := tidx;
        end;
      end;
end;

class function TTilingEncoder.GetTileZoneSum(const ATile: TTile; AOnPal: Boolean; x, y, w, h: Integer): Integer;
var
  i, j: Integer;
  r, g, b: Byte;
begin
  Result := 0;
  if AOnPal then
  begin
   for j := y to y + h - 1 do
     for i := x to x + w - 1 do
       Result += ATile.PalPixels[j, i];
  end
  else
  begin
    for j := y to y + h - 1 do
      for i := x to x + w - 1 do
      begin
        FromRGB(ATile.RGBPixels[j, i], r, g, b);
        Result += r;
        Result += g;
        Result += b;
      end;
  end;
end;

class procedure TTilingEncoder.GetTileHVMirrorHeuristics(const ATile: TTile; AOnPal: Boolean; out AHMirror, AVMirror: Boolean);
var
  q00, q01, q10, q11: Integer;
begin
  // enforce an heuristical 'spin' on tiles mirrors (brighter top-left corner)

  q00 := GetTileZoneSum(ATile, AOnPal, 0, 0, cTileWidth div 2, cTileWidth div 2);
  q01 := GetTileZoneSum(ATile, AOnPal, cTileWidth div 2, 0, cTileWidth div 2, cTileWidth div 2);
  q10 := GetTileZoneSum(ATile, AOnPal, 0, cTileWidth div 2, cTileWidth div 2, cTileWidth div 2);
  q11 := GetTileZoneSum(ATile, AOnPal, cTileWidth div 2, cTileWidth div 2, cTileWidth div 2, cTileWidth div 2);

  AHMirror := q00 + q10 < q01 + q11;
  AVMirror := q00 + q01 < q10 + q11;
end;

function CompareTileIdxsUseCountPalPixels(Item1, Item2, UserParameter:Pointer):Integer;
var
  Encoder: TTilingEncoder absolute UserParameter;
  t1, t2: PTile;
begin
  t1 := Encoder.FTiles[PInteger(Item1)^];
  t2 := Encoder.FTiles[PInteger(Item2)^];

  Result := CompareValue(t2^.UseCount, t1^.UseCount);

  if Result = 0 then
    Result := t1^.ComparePalPixelsTo(t2^);
end;

function CompareTileIdxsPalPixels(Item1, Item2, UserParameter:Pointer):Integer;
var
  Encoder: TTilingEncoder absolute UserParameter;
  t1, t2: PTile;
begin
  t1 := Encoder.FTiles[PInteger(Item1)^];
  t2 := Encoder.FTiles[PInteger(Item2)^];

  Result := t1^.ComparePalPixelsTo(t2^);
end;

procedure TTilingEncoder.SaveStream(AStream: TStream);
const
  CMinBlkSkipCount = 4;
  CMaxBlkSkipCount = 1 shl CGTMCommandBits;
var
  ZStream: TMemoryStream;
  perKfTiles: TIntegerDynArray2;
  globalTiles: TIntegerDynArray;

  procedure DoDWord(v: Cardinal);
  begin
    ZStream.WriteDWord(v);
  end;

  procedure DoWord(v: Word);
  begin
    ZStream.WriteWord(v);
  end;

  procedure DoByte(v: Byte);
  begin
    ZStream.WriteByte(v);
  end;

  procedure DoCmd(Cmd: TGTMCommand; Data: Cardinal);
  begin
    assert(Data < (1 shl CGTMCommandBits));
    assert(Ord(Cmd) < CGTMCommandsCount);

    DoWord((Data shl CGTMCommandCodeBits) or Ord(Cmd));
  end;

  procedure DoAltCmd(Cmd: TGTMCommand; AltCmd: TGTMCommand; IsAlt: Boolean; Data: Cardinal);
  begin
    if IsAlt then
      DoCmd(AltCmd, Data)
    else
      DoCmd(Cmd, Data);
  end;

  procedure DoTMI(const TMI: TTileMapItem);
  var
    finalTileIdx: Integer;
    attrs: Word;
    isLongOffsets, isKeyFrameTile, isTile32, isPalTile: Boolean;
  begin
    if TMI.IsMotion then
    begin
      isLongOffsets := not InRange(TMI.MotionX, -32, 31) or not InRange(TMI.MotionY, -32, 31) or (TMI.MotionBackBufferOffset > 1);

      if isLongOffsets then
      begin
        DoCmd(gtPredictedTileOffsets8x8, TMI.MotionBackBufferOffset - 1);
        DoByte(PByte(@TMI.MotionX)^);
        DoByte(PByte(@TMI.MotionY)^);
      end
      else
      begin
        attrs := (PByte(@TMI.MotionX)^ and 63) or ((PByte(@TMI.MotionY)^ and 63) shl 6);

        DoCmd(gtPredictedTileOffsets6x6, attrs);
      end;
    end
    else
    begin
      attrs := (Ord(TMI.VMirror) shl 1) or Ord(TMI.HMirror);
      finalTileIdx := FTiles[TMI.TileIdx]^.TmpIndex;

      isKeyFrameTile := finalTileIdx >= Length(globalTiles);
      if isKeyFrameTile then
      begin
        finalTileIdx -= Length(globalTiles);
        Assert(finalTileIdx >= 0);
      end;

      isTile32 := finalTileIdx > High(Word);
      isPalTile := True;

      if isPalTile then
      begin
        DoCmd(gtPalTile, attrs or (Ord(isKeyFrameTile) shl 2));
        DoDWord(finalTileIdx);
        DoWord(TMI.PalIdx);
      end
      else
      begin
        if isTile32 then
        begin
          DoAltCmd(gtGlobalTile32, gtKeyFrmTile32, isKeyFrameTile, attrs);
          DoDWord(finalTileIdx);
        end
        else
        begin
          DoAltCmd(gtGlobalTile16, gtKeyFrmTile16, isKeyFrameTile, attrs);
          DoWord(finalTileIdx);
        end;
      end;
    end;
  end;

  procedure WritePalettes;
  //var
    //colIdx, palIdx, col: Integer;
  begin
    //for palIdx := 0 to PaletteCount - 1 do
    //begin
    //  DoCmd(gtLoadPalette, (0 shl 6) or (FPaletteSize - 1));
    //  DoWord(palIdx);
    //  for colIdx := 0 to FPaletteSize - 1 do
    //  begin
    //    col := cDitheringNullColor;
    //    if InRange(palIdx, 0, High(FPalettes)) and InRange(colIdx, 0, High(FPalettes[palIdx].PaletteRGB)) then
    //      col := FPalettes[palIdx].PaletteRGB[colIdx];
    //
    //    if col = cDitheringNullColor then
    //      col := $ffffff;
    //
    //    DoDWord(col or $ff000000);
    //  end;
    //end;
  end;

  procedure WriteTiles(const AList: TIntegerDynArray; IsKF: Boolean; AStart: Integer = 0);
  var
    tx, ty, tlIdx: Integer;
    isNibbleCoded: Boolean;
    T: PTile;
  begin
    if Length(AList) > 0 then
    begin
      isNibbleCoded := FPaletteSize <= 16;

      DoCmd(gtTileSet, Ord(IsKF) or (Ord(isNibbleCoded) shl 1));
      DoDWord(AStart); // start tile
      DoDWord(AStart + High(AList)); // end tile

      //for tlIdx := 0 to High(AList) do
      //  DoWord(Tiles[AList[tlIdx]]^.PalIdx);

      if isNibbleCoded then
      begin
        for tlIdx := 0 to High(AList) do
        begin
          T := Tiles[AList[tlIdx]];
          for ty := 0 to cTileWidth - 1 do
            for tx := 0 to cTileWidth - 1 do
              if not Odd(tx) then
                DoByte((T^.PalPixels[ty, tx] and 15) + ((T^.PalPixels[ty, tx + 1] and 15) shl 4));
        end;
      end
      else
      begin
        for tlIdx := 0 to High(AList) do
          ZStream.Write(Tiles[AList[tlIdx]]^.GetPalPixelsPtr^[0, 0], sqr(cTileWidth));
      end;
    end;
  end;

  procedure WriteDimensions;
  var
    kfIdx, maxTileCount: Integer;
  begin
    maxTileCount := 0;
    for kfIdx := 0 to High(perKfTiles) do
      maxTileCount := max(maxTileCount, Length(perKfTiles[kfIdx]));

    DoCmd(gtSetDimensions, 0);
    DoDWord(FTileMapWidth); // frame tilemap width
    DoDWord(FTileMapHeight); // frame tilemap height
    DoDWord(round(1000*1000*1000 / FFramesPerSecond)); // frame length in nanoseconds
    DoDWord(Length(globalTiles)); // global tile count
    DoDWord(maxTileCount); // maximum keyframe tile count
  end;

  procedure WriteSettings;
  begin
    DoCmd(gtExtendedCommand, 0);
    ZStream.WriteAnsiString(GetSettings);
  end;

  procedure MapTiles;
  var
    tIdx, iTIdx, frmIdx, sy, sx, kfIdx: Integer;
    perKFPos: TIntegerDynArray;
    globalPos: Integer;
    TMI: PTileMapItem;
    tile: PTile;
  begin
    // init

    for tIdx := 0 to High(FTiles) do
      FTiles[tIdx]^.TmpIndex := -1;

    // tag tiles with unique KF index

    for frmIdx := 0 to High(FFrames) do
      for sy := 0 to FTileMapHeight - 1 do
        for sx := 0 to FTileMapWidth - 1 do
        begin
          TMI := @FFrames[frmIdx].TileMap[sy, sx];

          if TMI^.IsPredicted then
            Continue;

          tIdx := TMI^.TileIdx;
          Assert(tIdx >= 0);

          tile := FTiles[tIdx];
          kfIdx := FFrames[frmIdx].PKeyFrame.Index;

          if tile^.TmpIndex < 0 then
            tile^.TmpIndex := kfIdx
          else if tile^.TmpIndex <> kfIdx then
            tile^.TmpIndex := High(Integer);
        end;

    // count tiles

    SetLength(perKFPos, Length(FKeyFrames));
    globalPos := 0;
    for tIdx := 0 to High(FTiles) do
    begin
      tile := FTiles[tIdx];
      kfIdx := tile^.TmpIndex;

      if kfIdx >= 0 then
      begin
        if kfIdx < High(Integer) then
          Inc(perKFPos[kfIdx])
        else
          Inc(globalPos);
      end;
    end;

    // dim arrays

    SetLength(globalTiles, globalPos);
    globalPos := 0;
    SetLength(perKfTiles, Length(FKeyFrames));
    for kfIdx := 0 to High(perKfTiles) do
    begin
      SetLength(perKfTiles[kfIdx], perKFPos[kfIdx]);
      perKFPos[kfIdx] := 0;
    end;

    // fill arrays with tile indexes

    for tIdx := 0 to High(FTiles) do
    begin
      tile := FTiles[tIdx];
      kfIdx := tile^.TmpIndex;

      if kfIdx >= 0 then
      begin
        if kfIdx < High(Integer) then
        begin
          perKfTiles[kfIdx, perKFPos[kfIdx]] := tIdx;
          Inc(perKFPos[kfIdx]);
        end
        else
        begin
          globalTiles[globalPos] := tIdx;
          Inc(globalPos);
        end;
      end;
    end;

    // sort arrays

    if Assigned(globalTiles) then
      QuickSort(globalTiles[0], 0, High(globalTiles), SizeOf(Integer), @CompareTileIdxsUseCountPalPixels, Self);

    for kfIdx := 0 to High(perKfTiles) do
      if Assigned(perKfTiles[kfIdx]) then
        QuickSort(perKfTiles[kfIdx, 0], 0, High(perKfTiles[kfIdx]), SizeOf(Integer), @CompareTileIdxsPalPixels, Self);

    // map tiles to final indexes thru TmpIndex

    for iTIdx := 0 to High(globalTiles) do
      FTiles[globalTiles[iTIdx]]^.TmpIndex := iTIdx;

    for kfIdx := 0 to High(perKfTiles) do
      for iTIdx := 0 to High(perKfTiles[kfIdx]) do
        FTiles[perKfTiles[kfIdx, iTIdx]]^.TmpIndex := iTIdx + Length(globalTiles);

    // log TileCount

    WriteLn('Global      , TileCount: ', Length(globalTiles):8);
    for kfIdx := 0 to High(perKfTiles) do
      WriteLn('KF: ', FKeyFrames[kfIdx].StartFrame:8,', TileCount: ', Length(perKfTiles[kfIdx]):8);
  end;

var
  StartPos, StreamSize, LastKF, KFFrmCnt, KFSize, BlkSkipCount: Integer;
  kfIdx, frmIdx, yx, yxs, cs, sx, sy: Integer;
  bpsAcc: UInt64;
  IsKF: Boolean;
  KeyFrame: TKeyFrame;
  Frame: TFrame;
  Header: TGTMHeader;
  KFInfo: array of TGTMKeyFrameInfo;
begin
  StartPos := AStream.Size;

  FillChar(Header, SizeOf(Header), 0);
  Header.FourCC := 'GTMv';
  Header.RIFFSize := SizeOf(Header) - SizeOf(Header.FourCC) - SizeOf(Header.RIFFSize);
  Header.EncoderVersion := 6; // 2 -> fixed blending extents; 3 -> *AddlBlendTileIdx; 4 -> PredictMotion; 5 -> (unreleased); 6 -> Blend,Glob/KF,TilePalIdxs
  Header.FramePixelWidth := FScreenWidth;
  Header.FramePixelHeight := FScreenHeight;
  Header.KFCount := Length(FKeyFrames);
  Header.FrameCount := Length(FFrames);
  Header.AverageBytesPerSec := 0;
  Header.KFMaxBytesPerSec := 0;
  Header.PSNRHVS := Round(FReconstructPSNR * 1000.0 * 1000.0);
  AStream.Write(Header, SizeOf(Header));

  SetLength(KFInfo, Length(FKeyFrames));
  for kfIdx := 0 to High(FKeyFrames) do
  begin
    FillChar(KFInfo[kfIdx], SizeOf(KFInfo[0]), 0);
    KFInfo[kfIdx].FourCC := 'GTMk';
    KFInfo[kfIdx].RIFFSize := SizeOf(KFInfo[0]) - SizeOf(KFInfo[0].FourCC) - SizeOf(KFInfo[0].RIFFSize);
    KFInfo[kfIdx].KFIndex := kfIdx;
    KFInfo[kfIdx].FrameIndex := FKeyFrames[kfIdx].StartFrame;
    KFInfo[kfIdx].TimeCodeMillisecond := Round(1000.0 * FKeyFrames[kfIdx].StartFrame / FFramesPerSecond);
    KFInfo[kfIdx].PSNRHVS := Round(FKeyFrames[kfIdx].ReconstructPSNR * 1000.0 * 1000.0);
    AStream.Write(KFInfo[kfIdx], SizeOf(KFInfo[0]));
  end;

  Header.WholeHeaderSize := AStream.Size - StartPos;

  StartPos := AStream.Size;

  ZStream := TMemoryStream.Create;
  try
    MapTiles;

    WriteSettings;
    WriteDimensions;
    WritePalettes;
    WriteTiles(globalTiles, False);

    bpsAcc := 0;
    LastKF := 0;
    for kfIdx := 0 to High(FKeyFrames) do
    begin
      KeyFrame := FKeyFrames[kfIdx];

      WriteTiles(perKfTiles[kfIdx], True);

      for frmIdx := KeyFrame.StartFrame to KeyFrame.EndFrame do
      begin
        Frame := FFrames[frmIdx];

        cs := 0;
        BlkSkipCount := 0;
        for yx := 0 to FTileMapSize - 1 do
        begin
          if BlkSkipCount > 0 then
          begin
            // handle an ongoing block skip

            Dec(BlkSkipCount);
          end
          else
          begin
            // find a potential new skip

            BlkSkipCount := 0;
            for yxs := yx to FTileMapSize - 1 do
            begin
              DivMod(yxs, FTileMapWidth, sy, sx);
              if not Frame.TileMap[sy, sx].IsSmoothed then
                Break;
              Inc(BlkSkipCount);
            end;
            BlkSkipCount := min(CMaxBlkSkipCount, BlkSkipCount);

            // filter using heuristics to avoid unbeneficial skips

            if BlkSkipCount >= CMinBlkSkipCount then
            begin
              //writeln('blk ', BlkSkipCount);

              DoCmd(gtPredictedOffsetBlock0x0, BlkSkipCount - 1);
              Inc(cs, BlkSkipCount);
              Dec(BlkSkipCount);
            end
            else
            begin
              // standard case: emit tilemap item

              BlkSkipCount := 0;

              DivMod(yx, FTileMapWidth, sy, sx);
              DoTMI(Frame.TileMap[sy, sx]);
              Inc(cs);
            end;
          end;
        end;
        Assert(cs = FTileMapSize, 'incomplete TM');
        Assert(BlkSkipCount = 0, 'pending skips');

        IsKF := (frmIdx = KeyFrame.EndFrame);

        DoCmd(gtFrameEnd, Ord(IsKF));

        if IsKF then
        begin
          KFFrmCnt := KeyFrame.EndFrame - LastKF + 1;
          LastKF := KeyFrame.EndFrame + 1;

          AStream.Position := AStream.Size;
          KFSize := AStream.Position;
          LZCompress(ZStream, AStream);

          KFSize := AStream.Size - KFSize;

          KFInfo[kfIdx].RawSize := ZStream.Size;
          KFInfo[kfIdx].CompressedSize := KFSize;
          Header.KFMaxBytesPerSec := max(Header.KFMaxBytesPerSec, round(KFSize * FFramesPerSecond / KFFrmCnt));
          bpsAcc += KFSize;

          WriteLn('KF: ', KeyFrame.StartFrame:8, ', FCnt: ', KFFrmCnt:4, ', Raw: ', KFInfo[kfIdx].RawSize / 1024:10:3, ' KB', ', Written: ', KFSize / 1024:10:3, ' KB', ', Bitrate: ', (KFSize / 1024.0 * 8.0 / KFFrmCnt):8:2, ' kbpf   (', (KFSize / 1024.0 * 8.0 / KFFrmCnt * FFramesPerSecond):8:2, ' kbps)');

          ZStream.Clear;
        end;
      end;
    end;
  finally
    ZStream.Free;
  end;

  Header.AverageBytesPerSec := round(bpsAcc * FFramesPerSecond / Length(FFrames));
  AStream.Position := 0;
  AStream.Write(Header, SizeOf(Header));
  for kfIdx := 0 to High(FKeyFrames) do
    AStream.Write(KFInfo[kfIdx], SizeOf(KFInfo[0]));
  AStream.Position := AStream.Size;

  StreamSize := AStream.Size - StartPos;

  WriteLn('Written: ', StreamSize / 1024:10:3, ' KBytes', ', Bitrate: ', (StreamSize / 1024.0 * 8.0 / Length(FFrames)):8:2, ' kbpf  (', (StreamSize / 1024.0 * 8.0 / Length(FFrames) * FFramesPerSecond):8:2, ' kbps)');
end;

constructor TTilingEncoder.Create;
begin
  FormatSettings.DecimalSeparator := '.';
  InitializeCriticalSection(FCS);

  FGamma[0] := 1.0;
  FGamma[1] := 0.6;

  FInputBitmap := TBitmap.Create;
  FOutputBitmap := TBitmap.Create;
  FTilesBitmap := TBitmap.Create;

  FRenderOuptutFrameIndex := -1;
  FRenderPredicted := True;
  FRenderMirrored := True;
  FRenderOutputDithered := True;

  FRenderPage := rpOutput;
  ClearAll(False);
  ReframeUI(40, 30);
  FFramesPerSecond := 24.0;

  LoadDefaultSettings;
end;

destructor TTilingEncoder.Destroy;
begin
  ClearAll(False);

  DeleteCriticalSection(FCS);

  FInputBitmap.Free;
  FOutputBitmap.Free;
  FTilesBitmap.Free;
end;

procedure TTilingEncoder.Run(AStep: TEncoderStep);
begin
  case AStep of
    esAll:
      RunRange(esLoad, esSave);
    esLoad:
      Load;
    esPreparePalettes:
      PreparePalettes;
    esDither:
      Dither;
    esPredict:
      PredictMotion;
    esReduce:
      Reduce;
    esReconstruct:
      Reconstruct;
    esReindex:
      Reindex(AStep);
    esSave:
      Save;
  end;
end;

procedure TTilingEncoder.RunRange(AStartStep, AEndStep: TEncoderStep);
var
  step: TEncoderStep;
begin
  for step := AStartStep to AEndStep do
    Run(step);
end;

end.

