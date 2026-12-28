import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:multistockfish/multistockfish.dart' as msf;

import 'chess.dart';

const bgColor = Color(0xFF312E2B);
const cardColor = Color(0xFF262421);
const greenColor = Color(0xFF81B64C);
Color lightSquare = const Color(0xFFEEEED2);
Color darkSquare = const Color(0xFF769656);

void main() => runApp(const ReviewApp());

class ReviewApp extends StatelessWidget {
  const ReviewApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'مراجعة المباراة',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        scaffoldBackgroundColor: bgColor,
        colorScheme: ColorScheme.fromSeed(
          seedColor: greenColor,
          brightness: Brightness.dark,
        ),
        cardColor: cardColor,
        appBarTheme: const AppBarTheme(
          backgroundColor: cardColor,
          foregroundColor: Colors.white,
        ),
        pageTransitionsTheme: const PageTransitionsTheme(
          builders: {
            TargetPlatform.android: FadeUpwardsPageTransitionsBuilder(),
          },
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            backgroundColor: greenColor,
            foregroundColor: Colors.white,
            textStyle: const TextStyle(fontWeight: FontWeight.bold),
          ),
        ),
      ),
      builder: (context, child) => Directionality(
        textDirection: TextDirection.rtl,
        child: child ?? const SizedBox(),
      ),
      home: const HomeScreen(),
    );
  }
}

// ---------------- محرك Stockfish ----------------

class EngineResult {
  final String? uci;
  final int? cp; // من وجهة نظر الأبيض
  final int? mate;
  EngineResult(this.uci, this.cp, this.mate);
}

class EngineService {
  static final EngineService instance = EngineService._();
  EngineService._();

  bool ready = true;
  bool _busy = false;
  msf.Stockfish? _local;
  bool _localFailed = false;
  Completer<EngineResult?>? _pending;
  int? _pendingCp;
  int? _pendingMate;
  bool _pendingWhite = true;

  Future<void> ensureStarted() async {}

  // Stockfish 19 داخل الهاتف: بلا نت وبلا حد طلبات
  Future<EngineResult?> _bestMoveLocal(
      String fen, bool whiteToMove, int depth,
      {List<String> options = const [], int? movetime}) async {
    if (_localFailed) return null;
    try {
      _local ??= await msf.Stockfish.create().timeout(
            const Duration(seconds: 20),
          );
      final engine = _local!;
      final completer = Completer<EngineResult?>();
      _pending = completer;
      _pendingCp = null;
      _pendingMate = null;
      _pendingWhite = whiteToMove;
      final subscription = engine.stdout.listen((line) {
        if (line.startsWith('info') && line.contains(' score ')) {
          final cpMatch = RegExp(r'score cp (-?\d+)').firstMatch(line);
          final mateMatch = RegExp(r'score mate (-?\d+)').firstMatch(line);
          if (cpMatch != null) {
            final value = int.parse(cpMatch.group(1)!);
            _pendingCp = _pendingWhite ? value : -value;
            _pendingMate = null;
          } else if (mateMatch != null) {
            final value = int.parse(mateMatch.group(1)!);
            _pendingMate = _pendingWhite ? value : -value;
            _pendingCp = null;
          }
        } else if (line.startsWith('bestmove')) {
          final parts = line.split(' ');
          final uci = parts.length > 1 && parts[1] != '(none)'
              ? parts[1]
              : null;
          if (!completer.isCompleted) {
            completer.complete(EngineResult(uci, _pendingCp, _pendingMate));
          }
        }
      });
      for (final option in options) {
        engine.stdin = option;
      }
      engine.stdin = 'position fen $fen';
      engine.stdin =
          'go depth ${depth < 16 ? 16 : depth} movetime ${movetime ?? 600}';
      final result = await completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () => null,
      );
      await subscription.cancel();
      return result;
    } catch (_) {
      _localFailed = true;
      return null;
    }
  }

  // نقلة بوت بمستوى صعوبة: مهارة وتصنيف مستهدف داخل المحرك المحلي
  Future<EngineResult?> botMove(
      String fen, bool whiteToMove, BotLevel level) async {
    if (_busy) return null;
    _busy = true;
    try {
      return await _bestMoveLocal(
        fen,
        whiteToMove,
        16,
        movetime: level.movetime,
        options: [
          'setoption name Skill Level value ${level.skill}',
          if (level.elo < 3200) 'setoption name UCI_LimitStrength value true',
          if (level.elo < 3200)
            'setoption name UCI_Elo value ${level.elo < 1320 ? 1320 : level.elo}',
          if (level.elo >= 3200)
            'setoption name UCI_LimitStrength value false',
        ],
      );
    } finally {
      _busy = false;
      // إعادة المحرك لقوته الكاملة من أجل التحليل
      try {
        _local?.stdin = 'setoption name Skill Level value 20';
        _local?.stdin = 'setoption name UCI_LimitStrength value false';
      } catch (_) {}
    }
  }

  // Stockfish عبر الإنترنت (stockfish.online): نرسل الوضع بصيغة FEN
  // وعمق البحث، فيرجع أفضل نقلة والتقييم. عند غياب الاتصال يرجع null
  // فيستعمل التطبيق محركه الداخلي الاحتياطي.
  Future<EngineResult?> bestMove(
      String fen, bool whiteToMove, int depth, int movetimeMs) async {
    if (_busy) return null;
    _busy = true;
    try {
      final local = await _bestMoveLocal(fen, whiteToMove, depth);
      if (local != null && local.uci != null) return local;
    } finally {
      _busy = false;
    }
    if (_busy) return null;
    _busy = true;
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 15);
    try {
      final uri = Uri.https('stockfish.online', '/api/s/v2.php', {
        'fen': fen,
        'depth': '$depth',
      });
      final request = await client.getUrl(uri);
      request.headers.set(HttpHeaders.userAgentHeader, 'chess-learning-app');
      final response = await request.close().timeout(
            const Duration(seconds: 30),
          );
      if (response.statusCode != 200) return null;
      final body = await response.transform(utf8.decoder).join();
      final data = jsonDecode(body) as Map<String, dynamic>;
      if (data['success'] != true) return null;
      final best = (data['bestmove'] as String? ?? '').split(' ');
      final uci = best.length > 1 ? best[1] : null;
      int? cp;
      final evaluation = data['evaluation'];
      if (evaluation is num) cp = (evaluation * 100).round();
      int? mate;
      final mateValue = data['mate'];
      if (mateValue is num) mate = mateValue.toInt();
      return EngineResult(uci, cp, mate);
    } catch (_) {
      return null;
    } finally {
      _busy = false;
      client.close(force: true);
    }
  }
}


const pieceGlyphs = {
  'K': '♚', 'Q': '♛', 'R': '♜', 'B': '♝', 'N': '♞', 'P': '♟',
};

class ChessBoard extends StatefulWidget {
  final Position pos;
  final bool flipped;
  final int? selected;
  final Set<int> targets;
  final int? lastFrom;
  final int? lastTo;
  final int? hintFrom;
  final int? hintTo;
  final void Function(int sq)? onTap;
  final void Function(int from, int to)? onDragMove;
  final int? arrowFrom;
  final int? arrowTo;
  final Color arrowColor;
  final String capturedPiece;

  const ChessBoard({
    super.key,
    required this.pos,
    this.flipped = false,
    this.selected,
    this.targets = const {},
    this.lastFrom,
    this.lastTo,
    this.hintFrom,
    this.hintTo,
    this.onTap,
    this.onDragMove,
    this.arrowFrom,
    this.arrowTo,
    this.arrowColor = greenColor,
    this.capturedPiece = '',
  });

  @override
  State<ChessBoard> createState() => _ChessBoardState();
}

class _ChessBoardState extends State<ChessBoard> {
  int? _dragSq;
  Offset? _dragPos; // موضع الإصبع داخل اللوحة

  Position get pos => widget.pos;
  bool get flipped => widget.flipped;

  bool get _animating =>
      widget.lastFrom != null &&
      widget.lastTo != null &&
      widget.lastFrom != widget.lastTo &&
      pos.b[widget.lastTo!].isNotEmpty &&
      _dragSq == null;

  int _squareAt(Offset local, double cell) {
    var dc = (local.dx / cell).floor().clamp(0, 7);
    var dr = (local.dy / cell).floor().clamp(0, 7);
    final r = flipped ? 7 - dr : dr;
    final c = flipped ? 7 - dc : dc;
    return r * 8 + c;
  }

  @override
  Widget build(BuildContext context) {
    final checkSq = pos.inCheck(pos.white) ? pos.kingSq(pos.white) : -1;
    final interactive = widget.onTap != null || widget.onDragMove != null;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: AspectRatio(
        aspectRatio: 1,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final cell = constraints.maxWidth / 8;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: interactive
                  ? (details) =>
                      widget.onTap?.call(_squareAt(details.localPosition, cell))
                  : null,
              onPanStart: interactive
                  ? (details) {
                      final sq = _squareAt(details.localPosition, cell);
                      if (pos.b[sq].isNotEmpty) {
                        setState(() {
                          _dragSq = sq;
                          _dragPos = details.localPosition;
                        });
                        widget.onTap?.call(sq);
                      }
                    }
                  : null,
              onPanUpdate: interactive
                  ? (details) {
                      if (_dragSq != null) {
                        setState(() => _dragPos = details.localPosition);
                      }
                    }
                  : null,
              onPanEnd: interactive
                  ? (details) {
                      if (_dragSq != null && _dragPos != null) {
                        final to = _squareAt(_dragPos!, cell);
                        final from = _dragSq!;
                        setState(() {
                          _dragSq = null;
                          _dragPos = null;
                        });
                        if (to != from) {
                          if (widget.onDragMove != null) {
                            widget.onDragMove!(from, to);
                          } else {
                            widget.onTap?.call(to);
                          }
                        }
                      }
                    }
                  : null,
              onPanCancel: () => setState(() {
                _dragSq = null;
                _dragPos = null;
              }),
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x66000000),
                      blurRadius: 14,
                      offset: Offset(0, 5),
                    ),
                  ],
                ),
                child: ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: Stack(
                  children: [
                    Column(
                      children: [
                        for (int dr = 0; dr < 8; dr++)
                          Expanded(
                            child: Row(
                              children: [
                                for (int dc = 0; dc < 8; dc++)
                                  _cell(dr, dc, cell, checkSq),
                              ],
                            ),
                          ),
                      ],
                    ),
                    if (_animating && widget.capturedPiece.isNotEmpty)
                      _fadingCaptured(cell),
                    if (_animating) _slidingPiece(cell),
                    if (widget.arrowFrom != null && widget.arrowTo != null)
                      Positioned.fill(
                        child: IgnorePointer(
                          child: TweenAnimationBuilder<double>(
                            key: ValueKey(
                                'arrow-${widget.arrowFrom}-${widget.arrowTo}'),
                            tween: Tween(begin: 0, end: 1),
                            duration: const Duration(milliseconds: 260),
                            curve: Curves.easeOutCubic,
                            builder: (context, t, child) =>
                                Opacity(opacity: t, child: child),
                            child: CustomPaint(
                              painter: ArrowPainter(
                                from: widget.arrowFrom!,
                                to: widget.arrowTo!,
                                flipped: flipped,
                                color: widget.arrowColor,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (_dragSq != null && _dragPos != null)
                      _draggedPiece(cell),
                  ],
                ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _pieceImage(String piece, double cell) {
    return Stack(
      alignment: Alignment.center,
      children: [
        Transform.translate(
          offset: Offset(0, cell * 0.045),
          child: Opacity(
            opacity: 0.28,
            child: ColorFiltered(
              colorFilter:
                  const ColorFilter.mode(Colors.black, BlendMode.srcIn),
              child: Image.asset(
                'assets/pieces/${isWhitePiece(piece) ? 'w' : 'b'}'
                '${piece.toLowerCase()}.png',
                width: cell * 0.94,
                height: cell * 0.94,
                errorBuilder: (context, error, stackTrace) =>
                    const SizedBox(),
              ),
            ),
          ),
        ),
        _pieceImagePlain(piece, cell),
      ],
    );
  }

  Widget _pieceImagePlain(String piece, double cell) {
    return Image.asset(
      'assets/pieces/${isWhitePiece(piece) ? 'w' : 'b'}'
      '${piece.toLowerCase()}.png',
      width: cell * 0.94,
      height: cell * 0.94,
      errorBuilder: (context, error, stackTrace) => Text(
        pieceGlyphs[piece.toUpperCase()] ?? '',
        style: TextStyle(
          fontSize: cell * 0.8,
          height: 1,
          color: isWhitePiece(piece) ? Colors.white : const Color(0xFF141414),
        ),
      ),
    );
  }

  Widget _draggedPiece(double cell) {
    final piece = pos.b[_dragSq!];
    return Positioned(
      left: _dragPos!.dx - cell / 2,
      top: _dragPos!.dy - cell * 0.72,
      width: cell,
      height: cell,
      child: IgnorePointer(
        child: Transform.scale(
          scale: 1.12,
          child: _pieceImage(piece, cell),
        ),
      ),
    );
  }

  Widget _slidingPiece(double cell) {
    final piece = pos.b[widget.lastTo!];
    double displayX(int sq) => (flipped ? 7 - colOf(sq) : colOf(sq)) * cell;
    double displayY(int sq) => (flipped ? 7 - rowOf(sq) : rowOf(sq)) * cell;
    return TweenAnimationBuilder<double>(
      key: ValueKey('slide-${widget.lastFrom}-${widget.lastTo}-${pos.fen()}'),
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Positioned(
        left: displayX(widget.lastFrom!) +
            (displayX(widget.lastTo!) - displayX(widget.lastFrom!)) * t,
        top: displayY(widget.lastFrom!) +
            (displayY(widget.lastTo!) - displayY(widget.lastFrom!)) * t,
        width: cell,
        height: cell,
        child: IgnorePointer(
          child: Transform.scale(
            scale: 1 + 0.09 * sin(pi * t),
            child: child,
          ),
        ),
      ),
      child: Center(child: _pieceImage(piece, cell)),
    );
  }

  Widget _fadingCaptured(double cell) {
    double displayX(int sq) => (flipped ? 7 - colOf(sq) : colOf(sq)) * cell;
    double displayY(int sq) => (flipped ? 7 - rowOf(sq) : rowOf(sq)) * cell;
    return TweenAnimationBuilder<double>(
      key: ValueKey('fade-${widget.lastTo}-${pos.fen()}'),
      tween: Tween(begin: 1, end: 0),
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
      builder: (context, t, child) => Positioned(
        left: displayX(widget.lastTo!),
        top: displayY(widget.lastTo!),
        width: cell,
        height: cell,
        child: IgnorePointer(child: Opacity(opacity: t, child: child)),
      ),
      child: Center(child: _pieceImage(widget.capturedPiece, cell)),
    );
  }

  Widget _cell(int dr, int dc, double cell, int checkSq) {
    final r = flipped ? 7 - dr : dr;
    final c = flipped ? 7 - dc : dc;
    final sq = r * 8 + c;
    final isLight = (r + c) % 2 == 0;
    var color = isLight ? lightSquare : darkSquare;
    if (sq == widget.lastFrom || sq == widget.lastTo) {
      color = Color.alphaBlend(const Color(0x99F6F669), color);
    }
    if (sq == widget.hintFrom || sq == widget.hintTo) {
      color = Color.alphaBlend(const Color(0xAA4C9BE8), color);
    }
    if (sq == widget.selected) {
      color = Color.alphaBlend(const Color(0xCCF6F669), color);
    }
    if (sq == checkSq) {
      color = Color.alphaBlend(const Color(0xCCE5484D), color);
    }
    final piece = pos.b[sq];
    final isTarget = widget.targets.contains(sq);
    final coordColor = isLight ? darkSquare : lightSquare;
    final hidePiece =
        (_animating && sq == widget.lastTo) || sq == _dragSq;
    return Expanded(
      child: Container(
        color: color,
        child: Stack(
          children: [
            if (dc == 0)
              Positioned(
                top: 1,
                left: 2,
                child: Text('${8 - r}',
                    style: TextStyle(
                        fontSize: cell * 0.24,
                        fontWeight: FontWeight.bold,
                        color: coordColor)),
              ),
            if (dr == 7)
              Positioned(
                bottom: 0,
                right: 2,
                child: Text('abcdefgh'[c],
                    style: TextStyle(
                        fontSize: cell * 0.24,
                        fontWeight: FontWeight.bold,
                        color: coordColor)),
              ),
            if (piece.isNotEmpty && !hidePiece)
              Center(child: _pieceImage(piece, cell)),
            if (isTarget)
              Center(
                child: Container(
                  width: cell * (piece.isEmpty ? 0.3 : 0.92),
                  height: cell * (piece.isEmpty ? 0.3 : 0.92),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: piece.isEmpty
                        ? const Color(0x55000000)
                        : Colors.transparent,
                    border: piece.isEmpty
                        ? null
                        : Border.all(
                            color: const Color(0x66000000),
                            width: cell * 0.07),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class ArrowPainter extends CustomPainter {
  final int from;
  final int to;
  final bool flipped;
  final Color color;
  const ArrowPainter(
      {required this.from,
      required this.to,
      required this.flipped,
      this.color = greenColor});
  @override
  void paint(Canvas canvas, Size size) {
    final cell = size.width / 8;
    Offset center(int sq) => Offset(
          ((flipped ? 7 - colOf(sq) : colOf(sq)) + 0.5) * cell,
          ((flipped ? 7 - rowOf(sq) : rowOf(sq)) + 0.5) * cell,
        );
    final start = center(from);
    final end = center(to);
    final direction = (end - start) / (end - start).distance;
    final shaftEnd = end - direction * cell * 0.32;
    final paint = Paint()
      ..color = color.withOpacity(0.8)
      ..strokeWidth = cell * 0.22
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(start, shaftEnd, paint);
    final perpendicular = Offset(-direction.dy, direction.dx);
    final head = Path()
      ..moveTo(end.dx, end.dy)
      ..lineTo((shaftEnd + perpendicular * cell * 0.3).dx,
          (shaftEnd + perpendicular * cell * 0.3).dy)
      ..lineTo((shaftEnd - perpendicular * cell * 0.3).dx,
          (shaftEnd - perpendicular * cell * 0.3).dy)
      ..close();
    canvas.drawPath(head, Paint()..color = color.withOpacity(0.8));
    canvas.drawCircle(start, cell * 0.14,
        Paint()..color = color.withOpacity(0.8));
  }

  @override
  bool shouldRepaint(covariant ArrowPainter oldDelegate) =>
      oldDelegate.from != from || oldDelegate.to != to;
}

class HorizontalEvalBar extends StatelessWidget {
  final int? cp;
  const HorizontalEvalBar({super.key, required this.cp});
  @override
  Widget build(BuildContext context) {
    final value = (cp ?? 0).clamp(-1000, 1000);
    final whiteFraction = 0.5 + value / 2000;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.5, end: whiteFraction),
      duration: const Duration(milliseconds: 420),
      curve: Curves.easeOutCubic,
      builder: (context, fraction, child) => SizedBox(
        height: 10,
        child: LayoutBuilder(
          builder: (context, constraints) => Stack(
            children: [
              Container(color: const Color(0xFF403D39)),
              Container(
                width: constraints.maxWidth * fraction.clamp(0.02, 0.98),
                color: const Color(0xFFF0F0F0),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------- تصنيف النقلات ----------------

enum MoveClass {
  brilliant,
  great,
  best,
  excellent,
  good,
  book,
  inaccuracy,
  mistake,
  miss,
  blunder
}

extension MoveClassInfo on MoveClass {
  String get label {
    switch (this) {
      case MoveClass.brilliant:
        return 'مدهشة';
      case MoveClass.great:
        return 'رائعة';
      case MoveClass.best:
        return 'أفضل';
      case MoveClass.excellent:
        return 'ممتاز';
      case MoveClass.good:
        return 'جيد';
      case MoveClass.book:
        return 'كتاب';
      case MoveClass.inaccuracy:
        return 'غير دقيقة';
      case MoveClass.mistake:
        return 'خطأ';
      case MoveClass.miss:
        return 'أضاعت فرصة';
      case MoveClass.blunder:
        return 'خطأ فادح';
    }
  }

  String get symbol {
    switch (this) {
      case MoveClass.brilliant:
        return '!!';
      case MoveClass.great:
        return '!';
      case MoveClass.best:
        return '★';
      case MoveClass.excellent:
        return '👍';
      case MoveClass.good:
        return '✓';
      case MoveClass.book:
        return '📖';
      case MoveClass.inaccuracy:
        return '?!';
      case MoveClass.mistake:
        return '?';
      case MoveClass.miss:
        return '✕';
      case MoveClass.blunder:
        return '??';
    }
  }

  Color get color {
    switch (this) {
      case MoveClass.brilliant:
        return const Color(0xFF26C2A3);
      case MoveClass.great:
        return const Color(0xFF749BBF);
      case MoveClass.best:
        return const Color(0xFF81B64C);
      case MoveClass.excellent:
        return const Color(0xFF81B64C);
      case MoveClass.good:
        return const Color(0xFF95BB4A);
      case MoveClass.book:
        return const Color(0xFFD5A47F);
      case MoveClass.inaccuracy:
        return const Color(0xFFF7C631);
      case MoveClass.mistake:
        return const Color(0xFFE6912C);
      case MoveClass.miss:
        return const Color(0xFFFA412D);
      case MoveClass.blunder:
        return const Color(0xFFCA3431);
    }
  }
}

class ReviewedMove {
  final int index;
  final String san;
  final bool white;
  final MoveClass classification;
  final int cpLoss;
  final int evalAfterCp;
  final String? bestSan;
  final Move? bestMove;
  final String? replySan;
  final Move? replyMove;
  final double accuracy;
  const ReviewedMove({
    required this.index,
    required this.san,
    required this.white,
    required this.classification,
    required this.cpLoss,
    required this.evalAfterCp,
    required this.bestSan,
    required this.bestMove,
    this.replySan,
    this.replyMove,
    required this.accuracy,
  });
}

class GameData {
  String white = 'الأبيض';
  String black = 'الأسود';
  String whiteElo = '';
  String blackElo = '';
  String result = '*';
  String opening = '';
  String timeControl = '';
  String date = '';
  String whiteAvatar = '';
  String blackAvatar = '';
  List<Position> positions = [];
  List<Move> moves = [];
  List<String> sans = [];
}

// ---------------- جلب المباراة من chess.com وتحليلها ----------------

class GameFetcher {
  static Future<String> _get(String url) async {
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 20);
    try {
      final request = await client.getUrl(Uri.parse(url));
      request.headers.set(HttpHeaders.userAgentHeader, 'chess-review-app');
      final response =
          await request.close().timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        throw Exception('HTTP ${response.statusCode}');
      }
      return await response.transform(utf8.decoder).join();
    } finally {
      client.close(force: true);
    }
  }

  static Future<GameData> fromLink(String link, String username) async {
    final idMatch = RegExp(r'(\d{6,})').allMatches(link).lastOrNull;
    if (idMatch == null) throw Exception('لم أجد رقم المباراة في الرابط');
    final gameId = idMatch.group(1)!;
    final archivesBody = await _get(
        'https://api.chess.com/pub/player/${username.toLowerCase()}/games/archives');
    final archives =
        (jsonDecode(archivesBody)['archives'] as List).cast<String>();
    Map<String, dynamic>? found;
    for (final archive in archives.reversed.take(4)) {
      final body = await _get(archive);
      final games = (jsonDecode(body)['games'] as List)
          .cast<Map<String, dynamic>>();
      for (final game in games) {
        if ((game['url'] as String? ?? '').contains(gameId)) {
          found = game;
          break;
        }
      }
      if (found != null) break;
    }
    if (found == null) {
      throw Exception(
          'لم أجد المباراة في أرشيف $username. تأكد من اسم المستخدم والرابط.');
    }
    final data = fromPgn(found['pgn'] as String);
    data.whiteAvatar = await _avatar(data.white);
    data.blackAvatar = await _avatar(data.black);
    return data;
  }

  static Future<String> _avatar(String username) async {
    try {
      final body = await _get(
          'https://api.chess.com/pub/player/${username.toLowerCase()}');
      return jsonDecode(body)['avatar'] as String? ?? '';
    } catch (_) {
      return '';
    }
  }

  static Future<GameData> fromLichessLink(String link) async {
    final match = RegExp(r'lichess\.org/([A-Za-z0-9]{8})').firstMatch(link);
    if (match == null) throw Exception('لم أجد رقم مباراة Lichess في الرابط');
    final pgn = await _get(
        'https://lichess.org/game/export/${match.group(1)}?opening=true');
    return fromPgn(pgn);
  }

  static GameData fromPgn(String pgn) {
    final data = GameData();
    String header(String name) {
      final m = RegExp('\\[$name "([^"]*)"\\]').firstMatch(pgn);
      return m?.group(1) ?? '';
    }

    data.white = header('White').isEmpty ? data.white : header('White');
    data.black = header('Black').isEmpty ? data.black : header('Black');
    data.whiteElo = header('WhiteElo');
    data.blackElo = header('BlackElo');
    data.result = header('Result').isEmpty ? '*' : header('Result');
    data.timeControl = header('TimeControl');
    data.date = header('Date');
    final ecoUrl = header('ECOUrl');
    if (ecoUrl.isNotEmpty) {
      data.opening =
          ecoUrl.split('/').last.replaceAll('-', ' ');
    }
    var movetext = pgn.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
    movetext = movetext.replaceAll(RegExp(r'\{[^}]*\}'), ' ');
    movetext = movetext.replaceAll(RegExp(r'\$\d+'), ' ');
    final tokens = movetext
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .where((t) => !RegExp(r'^\d+\.+$').hasMatch(t))
        .where((t) => !['1-0', '0-1', '1/2-1/2', '*'].contains(t))
        .map((t) => t.replaceAll(RegExp(r'^\d+\.+'), ''))
        .where((t) => t.isNotEmpty)
        .toList();
    var pos = Position.start();
    data.positions.add(pos);
    for (final token in tokens) {
      final clean = token.replaceAll(RegExp(r'[!?]+$'), '');
      Move? move;
      for (final candidate in pos.legalMoves()) {
        if (pos.san(candidate).replaceAll(RegExp(r'[+#]$'), '') ==
            clean.replaceAll(RegExp(r'[+#]$'), '')) {
          move = candidate;
          break;
        }
      }
      if (move == null) break;
      data.sans.add(pos.san(move));
      data.moves.add(move);
      pos = pos.apply(move);
      data.positions.add(pos);
    }
    if (data.moves.isEmpty) throw Exception('لم أستطع قراءة نقلات المباراة');
    return data;
  }
}

class ReviewAnalyzer {
  static const _values = {
    'P': 100,
    'N': 320,
    'B': 330,
    'R': 500,
    'Q': 900,
    'K': 0
  };

  static double _winPercent(int cp) {
    final clamped = cp.clamp(-1500, 1500).toDouble();
    return 50 + 50 * (2 / (1 + exp(-0.00368208 * clamped)) - 1);
  }

  static Future<List<ReviewedMove>> analyze(
    GameData game, {
    required void Function(int done, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    final results = <EngineResult?>[];
    for (int i = 0; i < game.positions.length; i++) {
      if (isCancelled()) return [];
      final pos = game.positions[i];
      if (pos.legalMoves().isEmpty) {
        final cp = pos.inCheck(pos.white) ? (pos.white ? -10000 : 10000) : 0;
        results.add(EngineResult(null, cp, null));
      } else {
        final result =
            await EngineService.instance.bestMove(pos.fen(), pos.white, 12, 0);
        results.add(result ??
            EngineResult(pos.bestMoveBuiltin(3)?.uci, pos.evaluate(), null));
      }
      onProgress(i + 1, game.positions.length);
    }
    int evalOf(EngineResult? r) {
      if (r == null) return 0;
      if (r.mate != null) return r.mate! > 0 ? 10000 : -10000;
      return r.cp ?? 0;
    }

    final reviewed = <ReviewedMove>[];
    for (int i = 0; i < game.moves.length; i++) {
      final before = game.positions[i];
      final after = game.positions[i + 1];
      final white = before.white;
      final evalBefore = evalOf(results[i]).clamp(-1500, 1500);
      final evalAfter = evalOf(results[i + 1]).clamp(-1500, 1500);
      final rawLoss =
          white ? evalBefore - evalAfter : evalAfter - evalBefore;
      final cpLoss = rawLoss < 0 ? 0 : rawLoss;
      final bestUci = results[i]?.uci;
      final isBest = bestUci != null && bestUci == game.moves[i].uci;
      final moverBefore = white ? evalBefore : -evalBefore;
      final moverAfter = white ? evalAfter : -evalAfter;
      final sacrifice = _isSacrifice(game, i);
      MoveClass classification;
      if ((isBest || cpLoss <= 10) && sacrifice && moverAfter >= -100) {
        classification = MoveClass.brilliant;
      } else if (isBest && moverBefore < 100 && moverAfter >= 250) {
        classification = MoveClass.great;
      } else if (i < 8 && cpLoss <= 40) {
        classification = MoveClass.book;
      } else if (isBest) {
        classification = MoveClass.best;
      } else if (cpLoss <= 15) {
        classification = MoveClass.excellent;
      } else if (cpLoss <= 50) {
        classification = MoveClass.good;
      } else if (moverBefore >= 300 && moverAfter <= 100) {
        classification = MoveClass.miss;
      } else if (cpLoss <= 100) {
        classification = MoveClass.inaccuracy;
      } else if (cpLoss <= 250) {
        classification = MoveClass.mistake;
      } else {
        classification = MoveClass.blunder;
      }
      final winDiff = (_winPercent(moverBefore) - _winPercent(moverAfter))
          .clamp(0, 100)
          .toDouble();
      var accuracy = 103.1668 * exp(-0.04354 * winDiff) - 3.1669;
      accuracy = accuracy.clamp(0, 100).toDouble();
      final bestMove = bestUci == null ? null : before.moveFromUci(bestUci);
      final replyUci = i + 1 < results.length ? results[i + 1]?.uci : null;
      final replyMove =
          replyUci == null ? null : after.moveFromUci(replyUci);
      reviewed.add(ReviewedMove(
        index: i,
        san: game.sans[i],
        white: white,
        classification: classification,
        cpLoss: cpLoss,
        evalAfterCp: evalOf(results[i + 1]),
        bestSan: bestMove == null ? null : before.san(bestMove),
        bestMove: bestMove,
        replySan: replyMove == null ? null : after.san(replyMove),
        replyMove: replyMove,
        accuracy: accuracy,
      ));
      // after غير مستعمل مباشرة، لكنه يوثق الوضع الناتج
      assert(after.white == !white);
    }
    return reviewed;
  }

  static bool _isSacrifice(GameData game, int i) {
    final before = game.positions[i];
    final after = game.positions[i + 1];
    final move = game.moves[i];
    final movedValue = _values[before.b[move.from].toUpperCase()] ?? 0;
    if (movedValue < 300) return false;
    final capturedValue = _values[before.b[move.to].toUpperCase()] ?? 0;
    if (capturedValue >= movedValue - 100) return false;
    for (final reply in after.legalMoves()) {
      if (reply.to == move.to) {
        final attackerValue =
            _values[after.b[reply.from].toUpperCase()] ?? 0;
        if (attackerValue < movedValue - 100) return true;
      }
    }
    return false;
  }
}

// ---------------- الشاشة الرئيسية ----------------

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final linkController = TextEditingController();
  final usernameController = TextEditingController(text: 'abdrahimichawi');
  bool loading = false;

  @override
  void initState() {
    super.initState();
    const MethodChannel('chess/share')
        .invokeMethod<String>('getInitialText')
        .then((text) {
      if (text != null && text.trim().isNotEmpty && mounted) {
        setState(() => linkController.text = text.trim());
      }
    }).catchError((_) {});
  }
  bool cancelled = false;
  String status = '';
  double progress = 0;

  Future<void> _analyze() async {
    final input = linkController.text.trim();
    if (input.isEmpty) {
      setState(() => status = 'الصق رابط المباراة أو نص PGN أولا');
      return;
    }
    setState(() {
      loading = true;
      cancelled = false;
      progress = 0;
      status = 'جار جلب المباراة...';
    });
    try {
      final GameData game;
      if (input.contains('lichess.org')) {
        game = await GameFetcher.fromLichessLink(input);
      } else if (input.contains('chess.com') ||
          input.startsWith('http://') ||
          input.startsWith('https://')) {
        game = await GameFetcher.fromLink(
            input, usernameController.text.trim());
      } else {
        game = GameFetcher.fromPgn(input);
      }
      if (!mounted || cancelled) return;
      setState(() => status =
          'وجدت مباراة ${game.white} ضد ${game.black} (${game.moves.length} نقلة). Stockfish يحلل...');
      final reviewed = await ReviewAnalyzer.analyze(
        game,
        onProgress: (done, total) {
          if (mounted) {
            setState(() {
              progress = done / total;
              status = 'Stockfish يحلل... $done من $total وضعا';
            });
          }
        },
        isCancelled: () => cancelled,
      );
      if (!mounted || cancelled) return;
      setState(() => loading = false);
      Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => SummaryScreen(game: game, reviewed: reviewed)),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        loading = false;
        status = 'حدث خطأ: ${e.toString().replaceAll('Exception: ', '')}';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('مراجعة المباراة',
            style: TextStyle(fontWeight: FontWeight.bold)),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Icon(Icons.analytics, size: 64, color: greenColor),
            const SizedBox(height: 12),
            const Text(
              'الصق رابط مباراة من chess.com أو Lichess أو نص PGN وسيحللها Stockfish مثل مراجعة chess.com',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 17, height: 1.5),
            ),
            const SizedBox(height: 20),
            TextField(
              controller: usernameController,
              decoration: const InputDecoration(
                labelText: 'اسم المستخدم في chess.com',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: linkController,
              maxLines: 3,
              decoration: const InputDecoration(
                labelText: 'رابط المباراة أو نص PGN',
                hintText: 'https://www.chess.com/game/live/...',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            if (loading) ...[
              LinearProgressIndicator(
                  value: progress == 0 ? null : progress,
                  color: greenColor,
                  backgroundColor: cardColor),
              const SizedBox(height: 12),
            ],
            ElevatedButton.icon(
              onPressed: loading ? null : _analyze,
              icon: const Icon(Icons.analytics),
              label: const Text('تحليل المباراة',
                  style: TextStyle(fontSize: 18)),
              style: ElevatedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(vertical: 16)),
            ),
            if (loading)
              TextButton(
                onPressed: () => setState(() {
                  cancelled = true;
                  loading = false;
                  status = 'ألغي التحليل';
                }),
                child: const Text('إلغاء'),
              ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: loading
                      ? null
                      : () async {
                          final pgn = await Navigator.push<String>(
                            context,
                            MaterialPageRoute(
                              builder: (_) => RecentGamesScreen(
                                  username: usernameController.text,
                                  lichess: false),
                            ),
                          );
                          if (pgn != null && pgn.isNotEmpty && mounted) {
                            setState(() => linkController.text = pgn);
                            _analyze();
                          }
                        },
                  icon: const Icon(Icons.history),
                  label: const Text('آخر مباريات chess.com'),
                ),
                OutlinedButton.icon(
                  onPressed: loading
                      ? null
                      : () async {
                          final pgn = await Navigator.push<String>(
                            context,
                            MaterialPageRoute(
                              builder: (_) => RecentGamesScreen(
                                  username: usernameController.text,
                                  lichess: true),
                            ),
                          );
                          if (pgn != null && pgn.isNotEmpty && mounted) {
                            setState(() => linkController.text = pgn);
                            _analyze();
                          }
                        },
                  icon: const Icon(Icons.history),
                  label: const Text('آخر مباريات Lichess'),
                ),
                OutlinedButton.icon(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const BookScreen())),
                  icon: const Icon(Icons.menu_book),
                  label: const Text('كتاب الدروس'),
                ),
                OutlinedButton.icon(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const BotScreen())),
                  icon: const Icon(Icons.smart_toy),
                  label: const Text('العب ضد بوت'),
                ),
                OutlinedButton.icon(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const PuzzleScreen())),
                  icon: const Icon(Icons.extension),
                  label: const Text('لغز اليوم'),
                ),
                OutlinedButton.icon(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(
                          builder: (_) => const HistoryScreen())),
                  icon: const Icon(Icons.bar_chart),
                  label: const Text('التاريخ'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            const Text('لون الرقعة', textAlign: TextAlign.center),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              alignment: WrapAlignment.center,
              children: [
                for (final theme in <(String, Color, Color)>[
                  ('أخضر', const Color(0xFFEEEED2), const Color(0xFF769656)),
                  ('بني', const Color(0xFFF0D9B5), const Color(0xFFB58863)),
                  ('أزرق', const Color(0xFFE3EBF3), const Color(0xFF1C72AD)),
                  ('رمادي', const Color(0xFFF0F0F0), const Color(0xFF8A8A8A)),
                ])
                  ChoiceChip(
                    label: Text(theme.$1),
                    selected: darkSquare == theme.$3,
                    onSelected: (_) => setState(() {
                      lightSquare = theme.$2;
                      darkSquare = theme.$3;
                    }),
                  ),
              ],
            ),
            if (status.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(status,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 15, height: 1.5)),
            ],
          ],
        ),
      ),
    );
  }
}

// ---------------- ملخص المراجعة مثل chess.com ----------------

class SummaryScreen extends StatelessWidget {
  final GameData game;
  final List<ReviewedMove> reviewed;
  const SummaryScreen({super.key, required this.game, required this.reviewed});

  double accuracyFor(bool white) {
    final mine = reviewed.where((r) => r.white == white).toList();
    if (mine.isEmpty) return 100;
    return mine.map((r) => r.accuracy).reduce((a, b) => a + b) / mine.length;
  }

  int countFor(bool white, MoveClass c) =>
      reviewed.where((r) => r.white == white && r.classification == c).length;

  int gameRating(bool white) {
    final elo = int.tryParse(white ? game.whiteElo : game.blackElo) ?? 800;
    final rating = elo + ((accuracyFor(white) - 75) * 8).round();
    return rating.clamp(100, 3000);
  }

  String coachComment() {
    final whiteAcc = accuracyFor(true);
    final blackAcc = accuracyFor(false);
    final winner = game.result == '1-0'
        ? game.white
        : game.result == '0-1'
            ? game.black
            : null;
    if (winner == null) {
      return 'مباراة متوازنة انتهت بالتعادل. الدقة: ${game.white} ${whiteAcc.toStringAsFixed(1)} مقابل ${blackAcc.toStringAsFixed(1)} لـ${game.black}.';
    }
    final winnerAcc = winner == game.white ? whiteAcc : blackAcc;
    final loserMistakes = reviewed
        .where((r) =>
            r.white != (winner == game.white) &&
            (r.classification == MoveClass.mistake ||
                r.classification == MoveClass.blunder ||
                r.classification == MoveClass.miss))
        .length;
    return 'أحسنت يا $winner! دقة ${winnerAcc.toStringAsFixed(1)}، واستغللت أخطاء الخصم ($loserMistakes) لتحويل الميزة إلى فوز.';
  }

  Widget _avatar(String url, String name) {
    return Container(
      width: 72,
      height: 72,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white24, width: 2),
        color: cardColor,
      ),
      clipBehavior: Clip.antiAlias,
      child: url.isEmpty
          ? const Icon(Icons.person, size: 44, color: Colors.white54)
          : Image.network(url,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) =>
                  const Icon(Icons.person, size: 44, color: Colors.white54)),
    );
  }

  void _openCategory(BuildContext context, bool white, MoveClass c) {
    final matches = reviewed
        .where((r) => r.white == white && r.classification == c)
        .map((r) => r.index)
        .toList();
    if (matches.isEmpty) return;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PlaybackScreen(
          game: game,
          reviewed: reviewed,
          initialIndex: matches.first,
          categoryMoves: matches,
          categoryLabel: c.label,
        ),
      ),
    );
  }

  Widget _countCell(BuildContext context, bool white, MoveClass c) {
    final count = countFor(white, c);
    return SizedBox(
      width: 52,
      child: InkWell(
        onTap: count == 0 ? null : () => _openCategory(context, white, c),
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text('$count',
              textAlign: TextAlign.center,
              style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                  color: c.color,
                  decoration:
                      count == 0 ? null : TextDecoration.underline,
                  decorationColor: c.color)),
        ),
      ),
    );
  }

  Widget _accuracyBox(double value, bool dark, {bool integer = false}) {
    return Container(
      width: 104,
      padding: const EdgeInsets.symmetric(vertical: 8),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF403D39) : const Color(0xFFF0F0F0),
        borderRadius: BorderRadius.circular(8),
      ),
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0, end: value),
        duration: const Duration(milliseconds: 800),
        curve: Curves.easeOutCubic,
        builder: (context, animated, child) => Text(
            integer
                ? animated.round().toString()
                : animated.toStringAsFixed(1).replaceAll('.', ','),
            style: TextStyle(
                fontSize: 27,
                fontWeight: FontWeight.bold,
                color: dark ? Colors.white : Colors.black),
            textAlign: TextAlign.center),
      ),
    );
  }

  IconData _phaseIcon(double accuracy) {
    if (accuracy >= 90) return Icons.star;
    if (accuracy >= 80) return Icons.thumb_up;
    if (accuracy >= 65) return Icons.check_circle;
    return Icons.warning_amber;
  }

  double _phaseAccuracy(bool white, int start, int end) {
    final mine = reviewed
        .where((r) => r.white == white && r.index >= start && r.index < end)
        .toList();
    if (mine.isEmpty) return 85;
    return mine.map((r) => r.accuracy).reduce((a, b) => a + b) / mine.length;
  }

  @override
  Widget build(BuildContext context) {
    HistoryStore.save(game, reviewed, this);
    final total = reviewed.length;
    final phases = <(String, int, int)>[
      ('الافتتاحية', 0, 16),
      ('التكتيكات', 0, total),
      ('استراتيجية', 16, total > 40 ? 40 : total),
      ('نهايات اللعب', total > 40 ? 40 : total, total),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text('مراجعة المباراة',
            style: TextStyle(fontWeight: FontWeight.bold)),
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(coachComment(),
                              style: const TextStyle(
                                  color: Colors.black,
                                  fontSize: 16,
                                  height: 1.5)),
                        ),
                      ),
                      const SizedBox(width: 10),
                      const CircleAvatar(
                        radius: 34,
                        backgroundColor: greenColor,
                        child:
                            Icon(Icons.school, size: 38, color: Colors.white),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Container(
                    height: 110,
                    decoration: BoxDecoration(
                      color: const Color(0xFF403D39),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: TweenAnimationBuilder<double>(
                      tween: Tween(begin: 0, end: 1),
                      duration: const Duration(milliseconds: 900),
                      curve: Curves.easeOutCubic,
                      builder: (context, t, child) => CustomPaint(
                        painter: EvalGraphPainter(reviewed, progress: t),
                        size: Size.infinite,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Column(
                          children: [
                            Text(game.white,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 16),
                                overflow: TextOverflow.ellipsis),
                            const SizedBox(height: 6),
                            _avatar(game.whiteAvatar, game.white),
                            if (game.whiteElo.isNotEmpty)
                              Text(game.whiteElo,
                                  style:
                                      const TextStyle(color: Colors.white60)),
                          ],
                        ),
                      ),
                      const Text('اللاعبين',
                          style: TextStyle(
                              fontSize: 17, fontWeight: FontWeight.bold)),
                      Expanded(
                        child: Column(
                          children: [
                            Text(game.black,
                                style: const TextStyle(
                                    fontWeight: FontWeight.bold, fontSize: 16),
                                overflow: TextOverflow.ellipsis),
                            const SizedBox(height: 6),
                            _avatar(game.blackAvatar, game.black),
                            if (game.blackElo.isNotEmpty)
                              Text(game.blackElo,
                                  style:
                                      const TextStyle(color: Colors.white60)),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (game.opening.isNotEmpty || game.result != '*')
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        '${game.opening}  •  ${game.result}${game.timeControl.isNotEmpty ? '  •  ${game.timeControl}' : ''}',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white60),
                      ),
                    ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      const SizedBox(
                        width: 110,
                        child: Text('الدقة',
                            style: TextStyle(
                                fontSize: 17, fontWeight: FontWeight.bold)),
                      ),
                      _accuracyBox(accuracyFor(true), false),
                      const Spacer(),
                      _accuracyBox(accuracyFor(false), true),
                    ],
                  ),
                  const Divider(height: 28),
                  Row(
                    children: [
                      const SizedBox(
                        width: 110,
                        child: Text('المهارات',
                            style: TextStyle(
                                fontSize: 17, fontWeight: FontWeight.bold)),
                      ),
                      Text(
                          '${countFor(true, MoveClass.brilliant) + countFor(true, MoveClass.great) + countFor(true, MoveClass.best)}+',
                          style: const TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF5DADE2))),
                      const Spacer(),
                      const CircleAvatar(
                        radius: 16,
                        backgroundColor: Color(0xFF3498DB),
                        child: Icon(Icons.star, color: Colors.white, size: 18),
                      ),
                    ],
                  ),
                  const Divider(height: 28),
                  for (final c in MoveClass.values)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 5),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 110,
                            child: Text(c.label,
                                style: const TextStyle(fontSize: 17)),
                          ),
                          _countCell(context, true, c),
                          Expanded(
                            child: Center(
                              child: CircleAvatar(
                                radius: 16,
                                backgroundColor: c.color,
                                child: Text(c.symbol,
                                    style: TextStyle(
                                        color: Colors.white,
                                        fontWeight: FontWeight.bold,
                                        fontSize:
                                            c == MoveClass.excellent ||
                                                    c == MoveClass.book
                                                ? 14
                                                : 13)),
                              ),
                            ),
                          ),
                          _countCell(context, false, c),
                        ],
                      ),
                    ),
                  const Divider(height: 28),
                  Row(
                    children: [
                      const SizedBox(
                        width: 110,
                        child: Text('تقييم المباراة',
                            style: TextStyle(
                                fontSize: 17, fontWeight: FontWeight.bold)),
                      ),
                      _accuracyBox(gameRating(true).toDouble(), false,
                          integer: true),
                      const Spacer(),
                      _accuracyBox(gameRating(false).toDouble(), true,
                          integer: true),
                    ],
                  ),
                  const SizedBox(height: 18),
                  const Text('إحصاءات متقدمة',
                      textAlign: TextAlign.center,
                      style:
                          TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 10),
                  for (final phase in phases)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 130,
                            child: Text(phase.$1,
                                style: const TextStyle(fontSize: 17)),
                          ),
                          Expanded(
                            child: Center(
                              child: CircleAvatar(
                                radius: 16,
                                backgroundColor: greenColor,
                                child: Icon(
                                    _phaseIcon(_phaseAccuracy(
                                        true, phase.$2, phase.$3)),
                                    color: Colors.white,
                                    size: 18),
                              ),
                            ),
                          ),
                          const SizedBox(width: 52),
                        ],
                      ),
                    ),
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () {
                            Clipboard.setData(ClipboardData(
                                text:
                                    'مراجعة مباراة ${game.white} ضد ${game.black}: الدقة ${accuracyFor(true).toStringAsFixed(1)} مقابل ${accuracyFor(false).toStringAsFixed(1)}، النتيجة ${game.result}'));
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                    content: Text('نُسخ ملخص المراجعة')));
                          },
                          icon: const Icon(Icons.share),
                          label: const Text('مشاركة'),
                          style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFF403D39),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10)),
                              padding:
                                  const EdgeInsets.symmetric(vertical: 14)),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.add),
                          label: const Text('مباراة جديدة'),
                          style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFF403D39),
                              foregroundColor: Colors.white,
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(10)),
                              padding:
                                  const EdgeInsets.symmetric(vertical: 14)),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(14),
            child: ElevatedButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(
                    builder: (_) =>
                        PlaybackScreen(game: game, reviewed: reviewed)),
              ),
              style: ElevatedButton.styleFrom(
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10)),
                  padding: const EdgeInsets.symmetric(vertical: 18)),
              child: const Text('بدء المراجعة',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
            ),
          ),
        ],
      ),
    );
  }
}

class EvalGraphPainter extends CustomPainter {
  final List<ReviewedMove> reviewed;
  final double progress;
  EvalGraphPainter(this.reviewed, {this.progress = 1});
  @override
  void paint(Canvas canvas, Size size) {
    if (reviewed.isEmpty) return;
    final midY = size.height / 2;
    final linePaint = Paint()
      ..color = Colors.white38
      ..strokeWidth = 1;
    canvas.drawLine(Offset(0, midY), Offset(size.width, midY), linePaint);
    final points = <Offset>[];
    final visible = (reviewed.length * progress).ceil().clamp(1, reviewed.length);
    for (int i = 0; i < visible; i++) {
      final x = reviewed.length == 1
          ? size.width / 2
          : i / (reviewed.length - 1) * size.width;
      final cp = reviewed[i].evalAfterCp.clamp(-1000, 1000);
      final y = midY - cp / 1000 * (size.height / 2 - 6);
      points.add(Offset(x, y));
    }
    final area = Path()..moveTo(0, size.height);
    for (final point in points) {
      area.lineTo(point.dx, point.dy);
    }
    area
      ..lineTo(points.last.dx, size.height)
      ..close();
    canvas.drawPath(
        area, Paint()..color = Colors.white.withOpacity(0.85));
    for (int i = 0; i < points.length; i++) {
      final c = reviewed[i].classification;
      if (c == MoveClass.mistake ||
          c == MoveClass.blunder ||
          c == MoveClass.miss ||
          c == MoveClass.brilliant ||
          c == MoveClass.great) {
        canvas.drawCircle(points[i], 5, Paint()..color = c.color);
      }
    }
  }

  @override
  bool shouldRepaint(covariant EvalGraphPainter oldDelegate) =>
      oldDelegate.reviewed != reviewed ||
      oldDelegate.progress != progress;
}

// ---------------- تشغيل المراجعة نقلة بنقلة ----------------

class PlaybackScreen extends StatefulWidget {
  final GameData game;
  final List<ReviewedMove> reviewed;
  final int initialIndex;
  final List<int> categoryMoves;
  final String categoryLabel;
  const PlaybackScreen({
    super.key,
    required this.game,
    required this.reviewed,
    this.initialIndex = 0,
    this.categoryMoves = const [],
    this.categoryLabel = '',
  });
  @override
  State<PlaybackScreen> createState() => _PlaybackScreenState();
}

class _PlaybackScreenState extends State<PlaybackScreen> {
  late int selected = widget.initialIndex;

  void _nextInCategory() {
    final moves = widget.categoryMoves;
    if (moves.isEmpty) return;
    final current = moves.indexOf(selected);
    setState(() => selected = moves[(current + 1) % moves.length]);
    SoundService.forMove(widget.game, selected);
  }
  Timer? _autoTimer;
  bool get _playing => _autoTimer != null;

  void _toggleAutoplay() {
    if (_playing) {
      _autoTimer?.cancel();
      setState(() => _autoTimer = null);
      return;
    }
    if (selected >= widget.reviewed.length - 1) {
      setState(() => selected = 0);
    }
    _autoTimer = Timer.periodic(const Duration(milliseconds: 1000), (_) {
      if (!mounted) return;
      if (selected >= widget.reviewed.length - 1) {
        _autoTimer?.cancel();
        setState(() => _autoTimer = null);
      } else {
        setState(() => selected++);
        SoundService.forMove(widget.game, selected);
      }
    });
    setState(() {});
  }

  @override
  void dispose() {
    _autoTimer?.cancel();
    super.dispose();
  }

  String _explanation(ReviewedMove r) {
    final pawns = (r.cpLoss / 100).toStringAsFixed(1);
    switch (r.classification) {
      case MoveClass.brilliant:
        return 'نقلة مدهشة! تضحية صحيحة وStockfish يوافقك.';
      case MoveClass.great:
        return 'نقلة رائعة قلبت التقييم لصالحك.';
      case MoveClass.best:
        return 'هذه هي أفضل نقلة عند Stockfish.';
      case MoveClass.excellent:
        return 'نقلة ممتازة، قريبة جدا من اختيار Stockfish.';
      case MoveClass.good:
        return 'نقلة جيدة.${r.bestSan != null ? ' الأفضل كان: ${r.bestSan}' : ''}';
      case MoveClass.book:
        return 'نقلة من الكتاب، نظرية افتتاح معروفة.';
      case MoveClass.inaccuracy:
        return 'غير دقيقة: ${WhyExplainer.explain(widget.game, r)}';
      case MoveClass.mistake:
        return 'خطأ: ${WhyExplainer.explain(widget.game, r)}';
      case MoveClass.miss:
        return 'أضعت فرصة: ${WhyExplainer.explain(widget.game, r)}';
      case MoveClass.blunder:
        return 'خطأ فادح: ${WhyExplainer.explain(widget.game, r)}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.reviewed[selected];
    final isBad = r.classification == MoveClass.inaccuracy ||
        r.classification == MoveClass.mistake ||
        r.classification == MoveClass.miss ||
        r.classification == MoveClass.blunder;
    final showBest = !isBad &&
        r.bestMove != null &&
        r.classification != MoveClass.best &&
        r.classification != MoveClass.brilliant &&
        r.classification != MoveClass.book;
    final showReply = isBad && r.replyMove != null;
    return Scaffold(
      appBar: AppBar(title: const Text('مراجعة المباراة')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(widget.game.black,
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                  Text(
                      r.evalAfterCp.abs() >= 9000
                          ? 'مات قريب'
                          : 'التقييم: ${(r.evalAfterCp / 100).toStringAsFixed(1)}',
                      style: const TextStyle(color: greenColor)),
                ],
              ),
            ),
            const SizedBox(height: 6),
            HorizontalEvalBar(cp: r.evalAfterCp),
            GestureDetector(
              onHorizontalDragEnd: (details) {
                final velocity = details.primaryVelocity ?? 0;
                if (velocity < -250 &&
                    selected < widget.reviewed.length - 1) {
                  setState(() => selected++);
                  SoundService.forMove(widget.game, selected);
                } else if (velocity > 250 && selected > 0) {
                  setState(() => selected--);
                  SoundService.forMove(widget.game, selected);
                }
              },
              child: ChessBoard(
                pos: widget.game.positions[selected + 1],
                lastFrom: widget.game.moves[selected].from,
                lastTo: widget.game.moves[selected].to,
                arrowFrom: showReply
                    ? r.replyMove!.from
                    : showBest
                        ? r.bestMove!.from
                        : null,
                arrowTo: showReply
                    ? r.replyMove!.to
                    : showBest
                        ? r.bestMove!.to
                        : null,
                arrowColor:
                    showReply ? const Color(0xCCFA412D) : greenColor,
                capturedPiece:
                    widget.game.positions[selected]
                        .b[widget.game.moves[selected].to],
              ),
            ),
            HorizontalEvalBar(cp: r.evalAfterCp),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(widget.game.white,
                  style: const TextStyle(fontWeight: FontWeight.bold)),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: cardColor,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        TweenAnimationBuilder<double>(
                          key: ValueKey('badge-$selected'),
                          tween: Tween(begin: 0.4, end: 1),
                          duration: const Duration(milliseconds: 350),
                          curve: Curves.elasticOut,
                          builder: (context, scale, child) =>
                              Transform.scale(scale: scale, child: child),
                          child: CircleAvatar(
                            radius: 17,
                            backgroundColor: r.classification.color,
                            child: Text(r.classification.symbol,
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 13)),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            '${selected ~/ 2 + 1}${r.white ? '.' : '...'} ${r.san} — ${r.classification.label}',
                            style: const TextStyle(
                                fontSize: 17, fontWeight: FontWeight.bold),
                          ),
                        ),
                        Text(r.white ? widget.game.white : widget.game.black,
                            style: const TextStyle(color: Colors.white60)),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(_explanation(r),
                        style: const TextStyle(fontSize: 15, height: 1.5)),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  OutlinedButton.icon(
                    onPressed: selected > 0
                        ? () {
                            setState(() => selected--);
                            SoundService.forMove(widget.game, selected);
                          }
                        : null,
                    icon: const Icon(Icons.chevron_right),
                    label: const Text('السابقة'),
                  ),
                  IconButton.filled(
                    onPressed: _toggleAutoplay,
                    icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                    style: IconButton.styleFrom(
                        backgroundColor: greenColor),
                  ),
                  OutlinedButton.icon(
                    onPressed: selected < widget.reviewed.length - 1
                        ? () {
                            setState(() => selected++);
                            SoundService.forMove(widget.game, selected);
                          }
                        : null,
                    icon: const Icon(Icons.chevron_left),
                    label: const Text('التالية'),
                  ),
                ],
              ),
            ),
            if (r.bestMove != null &&
                (r.classification == MoveClass.mistake ||
                    r.classification == MoveClass.blunder ||
                    r.classification == MoveClass.miss ||
                    r.classification == MoveClass.inaccuracy)) ...[
              const SizedBox(height: 10),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: OutlinedButton.icon(
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          RetryScreen(game: widget.game, reviewed: r),
                    ),
                  ),
                  icon: const Icon(Icons.replay),
                  label: const Text('حاول بنفسك: جد النقلة الأفضل'),
                  style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12)),
                ),
              ),
            ],
            if (widget.categoryMoves.length > 1) ...[
              const SizedBox(height: 10),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: ElevatedButton.icon(
                  onPressed: _nextInCategory,
                  icon: const Icon(Icons.skip_next),
                  label: Text(
                      'النقلة التالية من صنف: ${widget.categoryLabel} (${widget.categoryMoves.indexOf(selected) + 1} من ${widget.categoryMoves.length})'),
                  style: ElevatedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 12)),
                ),
              ),
            ],
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final move in widget.reviewed)
                    ChoiceChip(
                      label: Text(
                          '${move.index ~/ 2 + 1}${move.white ? '.' : '...'} ${move.san} ${move.classification.symbol}'),
                      selected: move.index == selected,
                      selectedColor: move.classification.color,
                      onSelected: (_) =>
                          setState(() => selected = move.index),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------- الأصوات والتاريخ ----------------

class SoundService {
  static const _channel = MethodChannel('chess/sounds');
  static Future<void> play(String name) async {
    try {
      await _channel.invokeMethod('play', {'name': name});
    } catch (_) {}
  }

  static void forMove(GameData game, int index) {
    final before = game.positions[index];
    final move = game.moves[index];
    final after = game.positions[index + 1];
    if (after.inCheck(after.white)) {
      play('check');
    } else if (before.b[move.to].isNotEmpty) {
      play('capture');
    } else if (before.b[move.from].toUpperCase() == 'K' &&
        (colOf(move.to) - colOf(move.from)).abs() == 2) {
      play('castle');
    } else {
      play('move');
    }
  }
}

class HistoryStore {
  static final _savedKeys = <String>{};
  static Future<File> _file() async {
    final dir = Directory(
        '/data/data/com.abdrahim.chess_review/files');
    try {
      await dir.create(recursive: true);
      return File('${dir.path}/history.json');
    } catch (_) {
      return File('${Directory.systemTemp.path}/chess_review_history.json');
    }
  }

  static Future<List<Map<String, dynamic>>> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return [];
      final list = jsonDecode(await file.readAsString()) as List;
      return list.cast<Map<String, dynamic>>();
    } catch (_) {
      return [];
    }
  }

  static Future<void> save(
      GameData game, List<ReviewedMove> reviewed, SummaryScreen summary) async {
    final key =
        '${game.white}-${game.black}-${game.date}-${reviewed.length}-${game.result}';
    if (_savedKeys.contains(key)) return;
    _savedKeys.add(key);
    try {
      final entries = await load();
      if (entries.any((e) => e['key'] == key)) return;
      entries.insert(0, {
        'key': key,
        'date': DateTime.now().toIso8601String().substring(0, 10),
        'white': game.white,
        'black': game.black,
        'result': game.result,
        'opening': game.opening,
        'accWhite': summary.accuracyFor(true),
        'accBlack': summary.accuracyFor(false),
        'mistakesWhite': reviewed
            .where((r) =>
                r.white &&
                (r.classification == MoveClass.mistake ||
                    r.classification == MoveClass.blunder ||
                    r.classification == MoveClass.miss))
            .length,
        'mistakesBlack': reviewed
            .where((r) =>
                !r.white &&
                (r.classification == MoveClass.mistake ||
                    r.classification == MoveClass.blunder ||
                    r.classification == MoveClass.miss))
            .length,
      });
      final file = await _file();
      await file.writeAsString(jsonEncode(entries.take(100).toList()));
    } catch (_) {}
  }
}

class HistoryScreen extends StatelessWidget {
  const HistoryScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('تاريخ المراجعات')),
      body: FutureBuilder<List<Map<String, dynamic>>>(
        future: HistoryStore.load(),
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final entries = snapshot.data!;
          if (entries.isEmpty) {
            return const Center(
                child: Text('لا توجد مراجعات محفوظة بعد',
                    style: TextStyle(fontSize: 17)));
          }
          final avgAcc = entries
                  .map((e) => (e['accWhite'] as num).toDouble())
                  .reduce((a, b) => a + b) /
              entries.length;
          final totalMistakes = entries
              .map((e) => (e['mistakesWhite'] as num).toInt())
              .reduce((a, b) => a + b);
          return ListView(
            padding: const EdgeInsets.all(14),
            children: [
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                    color: cardColor,
                    borderRadius: BorderRadius.circular(10)),
                child: Text(
                  'مراجعات محفوظة: ${entries.length}\nمتوسط دقة الأبيض: ${avgAcc.toStringAsFixed(1)}\nمجموع الأخطاء الكبيرة للأبيض: $totalMistakes',
                  style: const TextStyle(fontSize: 16, height: 1.7),
                ),
              ),
              const SizedBox(height: 12),
              for (final e in entries)
                Card(
                  color: cardColor,
                  child: ListTile(
                    title: Text('${e['white']} ضد ${e['black']}'),
                    subtitle: Text(
                        '${e['date']} • ${e['result']} • الدقة ${(e['accWhite'] as num).toStringAsFixed(1)} مقابل ${(e['accBlack'] as num).toStringAsFixed(1)}${(e['opening'] as String).isNotEmpty ? '\n${e['opening']}' : ''}'),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

// ---------------- آخر المباريات من chess.com وLichess ----------------

class RecentGameItem {
  final String title;
  final String subtitle;
  final String pgn;
  const RecentGameItem(this.title, this.subtitle, this.pgn);
}

class RecentGamesScreen extends StatefulWidget {
  final String username;
  final bool lichess;
  const RecentGamesScreen(
      {super.key, required this.username, required this.lichess});
  @override
  State<RecentGamesScreen> createState() => _RecentGamesScreenState();
}

class _RecentGamesScreenState extends State<RecentGamesScreen> {
  late final Future<List<RecentGameItem>> _future = _fetch();

  Future<List<RecentGameItem>> _fetch() async {
    final user = widget.username.trim().toLowerCase();
    if (widget.lichess) {
      final body = await GameFetcher._get(
          'https://lichess.org/api/games/user/$user?max=20&pgnInJson=true&opening=true');
      final items = <RecentGameItem>[];
      for (final line in body.split('\n')) {
        if (line.trim().isEmpty) continue;
        final game = jsonDecode(line) as Map<String, dynamic>;
        final players = game['players'] as Map<String, dynamic>;
        String name(String side) =>
            ((players[side] as Map)['user'] as Map?)?['name'] as String? ??
            side;
        final winner = game['winner'] as String?;
        items.add(RecentGameItem(
          '${name('white')} ضد ${name('black')}',
          '${game['speed'] ?? ''} • ${winner == null ? 'تعادل' : 'فاز $winner'}',
          game['pgn'] as String? ?? '',
        ));
      }
      return items;
    }
    final archivesBody = await GameFetcher._get(
        'https://api.chess.com/pub/player/$user/games/archives');
    final archives =
        (jsonDecode(archivesBody)['archives'] as List).cast<String>();
    final items = <RecentGameItem>[];
    for (final archive in archives.reversed.take(2)) {
      final body = await GameFetcher._get(archive);
      final games =
          (jsonDecode(body)['games'] as List).cast<Map<String, dynamic>>();
      for (final game in games.reversed) {
        final white = game['white'] as Map<String, dynamic>;
        final black = game['black'] as Map<String, dynamic>;
        items.add(RecentGameItem(
          '${white['username']} (${white['rating']}) ضد ${black['username']} (${black['rating']})',
          '${game['time_class'] ?? ''} • ${white['result']} / ${black['result']}',
          game['pgn'] as String? ?? '',
        ));
        if (items.length >= 20) return items;
      }
    }
    return items;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
          title: Text(widget.lichess
              ? 'آخر مباريات Lichess'
              : 'آخر مباريات chess.com')),
      body: FutureBuilder<List<RecentGameItem>>(
        future: _future,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
                child: Padding(
              padding: const EdgeInsets.all(20),
              child: Text('تعذر جلب المباريات: ${snapshot.error}',
                  textAlign: TextAlign.center),
            ));
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }
          final items = snapshot.data!;
          if (items.isEmpty) {
            return const Center(child: Text('لا توجد مباريات'));
          }
          return ListView.builder(
            itemCount: items.length,
            itemBuilder: (context, i) => Card(
              color: cardColor,
              margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              child: ListTile(
                title: Text(items[i].title),
                subtitle: Text(items[i].subtitle),
                trailing: const Icon(Icons.analytics, color: greenColor),
                onTap: () => Navigator.pop(context, items[i].pgn),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ---------------- لغز اليوم من Lichess ----------------

class PuzzleScreen extends StatefulWidget {
  const PuzzleScreen({super.key});
  @override
  State<PuzzleScreen> createState() => _PuzzleScreenState();
}

class _PuzzleScreenState extends State<PuzzleScreen> {
  Position? pos;
  List<String> solution = [];
  int step = 0;
  int? selected;
  String status = 'جار جلب لغز اليوم...';
  int rating = 0;
  bool solved = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final body =
          await GameFetcher._get('https://lichess.org/api/puzzle/daily');
      final data = jsonDecode(body) as Map<String, dynamic>;
      final puzzle = data['puzzle'] as Map<String, dynamic>;
      final game = GameFetcher.fromPgn((data['game'] as Map)['pgn'] as String);
      final initialPly = puzzle['initialPly'] as int;
      setState(() {
        pos = game.positions[initialPly.clamp(0, game.positions.length - 1)];
        solution = (puzzle['solution'] as List).cast<String>();
        rating = puzzle['rating'] as int? ?? 0;
        status = pos!.white
            ? 'الأبيض يلعب ويفوز. جد أفضل نقلة'
            : 'الأسود يلعب ويفوز. جد أفضل نقلة';
      });
    } catch (e) {
      setState(() => status = 'تعذر جلب اللغز: $e');
    }
  }

  void _tryMove(int from, int to) {
    if (pos == null || solved || step >= solution.length) return;
    Move? move;
    for (final candidate in pos!.legalMoves()) {
      if (candidate.from == from && candidate.to == to) {
        move = candidate;
        break;
      }
    }
    if (move == null) return;
    if (move.uci == solution[step] ||
        (move.uci.length == 4 && solution[step].startsWith(move.uci))) {
      var next = pos!.apply(move);
      step++;
      SoundService.play('move');
      if (step >= solution.length) {
        setState(() {
          pos = next;
          solved = true;
          status = 'أحسنت! حللت لغز اليوم';
          selected = null;
        });
        SoundService.play('end');
        return;
      }
      final reply = next.moveFromUci(solution[step]);
      if (reply != null) {
        next = next.apply(reply);
        step++;
      }
      setState(() {
        pos = next;
        selected = null;
        status = step >= solution.length
            ? 'أحسنت! حللت لغز اليوم'
            : 'صحيح! أكمل الحل';
        solved = step >= solution.length;
      });
    } else {
      setState(() {
        selected = null;
        status = 'ليست النقلة الصحيحة، حاول مجددا';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final targets = selected == null || pos == null
        ? <int>{}
        : pos!
            .legalMoves()
            .where((m) => m.from == selected)
            .map((m) => m.to)
            .toSet();
    return Scaffold(
      appBar: AppBar(title: const Text('لغز اليوم')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (rating > 0)
              Text('تصنيف اللغز: $rating',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: Colors.white60)),
            const SizedBox(height: 8),
            if (pos != null)
              ChessBoard(
                pos: pos!,
                flipped: !pos!.white && step == 0,
                selected: selected,
                targets: targets,
                onTap: (sq) {
                  if (selected != null && targets.contains(sq)) {
                    _tryMove(selected!, sq);
                  } else {
                    setState(() => selected = sq);
                  }
                },
                onDragMove: _tryMove,
              ),
            const SizedBox(height: 14),
            Text(status,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 17)),
            if (solution.isNotEmpty && !solved)
              TextButton(
                onPressed: () => setState(
                    () => status = 'تلميح: النقلة تبدأ من ${solution[step].substring(0, 2)}'),
                child: const Text('تلميح'),
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------- إعادة محاولة الخطأ ----------------

class RetryScreen extends StatefulWidget {
  final GameData game;
  final ReviewedMove reviewed;
  const RetryScreen({super.key, required this.game, required this.reviewed});
  @override
  State<RetryScreen> createState() => _RetryScreenState();
}

class _RetryScreenState extends State<RetryScreen> {
  int? selected;
  String status = '';
  bool showBest = false;

  Position get pos => widget.game.positions[widget.reviewed.index];

  void _tryMove(int from, int to) {
    Move? move;
    for (final candidate in pos.legalMoves()) {
      if (candidate.from == from && candidate.to == to) move = candidate;
    }
    if (move == null) return;
    final best = widget.reviewed.bestMove;
    if (best != null && move.uci == best.uci) {
      setState(() {
        status = 'صحيح! هذه هي أفضل نقلة: ${widget.reviewed.bestSan}';
        showBest = true;
        selected = null;
      });
      SoundService.play('end');
    } else {
      setState(() {
        status =
            'ليست الأفضل. نقلتك في المباراة كانت ${widget.reviewed.san}، حاول مجددا';
        selected = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final targets = selected == null
        ? <int>{}
        : pos
            .legalMoves()
            .where((m) => m.from == selected)
            .map((m) => m.to)
            .toSet();
    return Scaffold(
      appBar: AppBar(title: const Text('حاول بنفسك')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'في المباراة لعبت ${widget.reviewed.san} وكانت ${widget.reviewed.classification.label}. جد النقلة الأفضل الآن',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 16, height: 1.5),
            ),
            const SizedBox(height: 12),
            ChessBoard(
              pos: pos,
              flipped: !pos.white,
              selected: selected,
              targets: targets,
              arrowFrom: showBest ? widget.reviewed.bestMove?.from : null,
              arrowTo: showBest ? widget.reviewed.bestMove?.to : null,
              onTap: (sq) {
                if (selected != null && targets.contains(sq)) {
                  _tryMove(selected!, sq);
                } else {
                  setState(() => selected = sq);
                }
              },
              onDragMove: _tryMove,
            ),
            const SizedBox(height: 14),
            if (status.isNotEmpty)
              Text(status,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 16, height: 1.5)),
            if (!showBest)
              TextButton(
                onPressed: () => setState(() {
                  showBest = true;
                  status = 'أفضل نقلة كانت: ${widget.reviewed.bestSan}';
                }),
                child: const Text('إظهار الحل'),
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------- شرح سبب الخطأ بقواعد تكتيكية ----------------

class WhyExplainer {
  static const _values = {
    'P': 100,
    'N': 320,
    'B': 330,
    'R': 500,
    'Q': 900,
    'K': 10000
  };
  static const _names = {
    'P': 'البيدق',
    'N': 'الحصان',
    'B': 'الفيل',
    'R': 'القلعة',
    'Q': 'الوزير',
    'K': 'الملك'
  };

  static int _value(String piece) =>
      piece.isEmpty ? 0 : _values[piece.toUpperCase()] ?? 0;
  static String _name(String piece) =>
      piece.isEmpty ? 'القطعة' : _names[piece.toUpperCase()] ?? 'القطعة';

  static List<int> _attackers(Position pos, int sq, bool byWhite) {
    final result = <int>[];
    for (int from = 0; from < 64; from++) {
      final piece = pos.b[from];
      if (piece.isEmpty || isWhitePiece(piece) != byWhite) continue;
      final copy = Position(List.of(pos.b), byWhite, {}, -1, 0, 1);
      if (copy
          .legalMoves()
          .any((m) => m.from == from && m.to == sq)) {
        result.add(from);
      }
    }
    return result;
  }

  static String explain(GameData game, ReviewedMove r) {
    final before = game.positions[r.index];
    final after = game.positions[r.index + 1];
    final move = game.moves[r.index];
    final moverWhite = r.white;
    final movedPiece = before.b[move.from];
    final reply = r.replyMove;
    final reasons = <String>[];

    if (r.evalAfterCp.abs() >= 9000) {
      final moverMated =
          moverWhite ? r.evalAfterCp < 0 : r.evalAfterCp > 0;
      if (moverMated) {
        reasons.add('هذه النقلة تسمح بمات قسري للخصم');
      }
    }

    if (reply != null) {
      final replyPiece = after.b[reply.from];
      final capturedByReply = after.b[reply.to];
      final afterReply = after.apply(reply);

      if (afterReply.legalMoves().isEmpty &&
          afterReply.inCheck(afterReply.white)) {
        final backRank = rowOf(reply.to) == 0 || rowOf(reply.to) == 7;
        reasons.add(backRank
            ? 'تسمح بمات في الصف الأخير بـ${r.replySan}'
            : 'تسمح بمات بـ${r.replySan}');
      } else if (capturedByReply.isNotEmpty &&
          _value(capturedByReply) >= 300) {
        final defenders = _attackers(after, reply.to, moverWhite);
        reasons.add(defenders.isEmpty
            ? 'تترك ${_name(capturedByReply)} على ${sqName(reply.to)} بلا حماية، فيأخذه الخصم مجانا بـ${r.replySan}'
            : 'تسمح للخصم بأخذ ${_name(capturedByReply)} على ${sqName(reply.to)} بـ${r.replySan} والخروج رابحا مادة');
      } else if (capturedByReply.isNotEmpty &&
          _value(capturedByReply) == 100) {
        reasons.add('تخسر بيدقا بـ${r.replySan}');
      }

      // شوكة: قطعة الرد تهاجم قطعتين قيمتين أو الملك وقطعة
      final attackedValuable = <int>[];
      for (int sq = 0; sq < 64; sq++) {
        final piece = afterReply.b[sq];
        if (piece.isEmpty || isWhitePiece(piece) != moverWhite) continue;
        if (_value(piece) < 300) continue;
        if (_attackers(afterReply, sq, !moverWhite)
            .contains(reply.to)) {
          attackedValuable.add(sq);
        }
      }
      if (attackedValuable.length >= 2) {
        reasons.add(
            'تسمح بشوكة ${_name(replyPiece)} بـ${r.replySan} تهاجم ${_name(afterReply.b[attackedValuable[0]])} و${_name(afterReply.b[attackedValuable[1]])} معا');
      }

      // هجوم مكشوف أو كش قوي
      if (afterReply.inCheck(moverWhite) &&
          reasons.isEmpty) {
        reasons.add(
            'تسمح بكش قوي بـ${r.replySan} يجبر ملكك على التحرك ويخسرك الوقت أو المادة');
      }

      // ربط: قطعة منزلقة على خط الملك
      if (reasons.isEmpty &&
          (replyPiece.toUpperCase() == 'B' ||
              replyPiece.toUpperCase() == 'R' ||
              replyPiece.toUpperCase() == 'Q')) {
        final kingSq = afterReply.b.indexOf(moverWhite ? 'K' : 'k');
        if (kingSq >= 0 &&
            _attackers(afterReply, kingSq, !moverWhite)
                .contains(reply.to)) {
          reasons.add(
              'تفتح خطا على ملكك، فيستغله الخصم بـ${r.replySan}');
        }
      }
    }

    // القطعة المنقولة معلقة
    if (reasons.isEmpty && _value(movedPiece) >= 300) {
      final attackers = _attackers(after, move.to, !moverWhite);
      final defenders = _attackers(after, move.to, moverWhite);
      if (attackers.isNotEmpty && defenders.isEmpty) {
        reasons.add(
            'تضع ${_name(movedPiece)} على ${sqName(move.to)} حيث يمكن أخذه بلا مقابل');
      }
    }

    // إضعاف الملك بتحريك بيدق أمامه
    if (reasons.isEmpty && movedPiece.toUpperCase() == 'P') {
      final kingSq = before.b.indexOf(moverWhite ? 'K' : 'k');
      if (kingSq >= 0 &&
          (colOf(move.from) - colOf(kingSq)).abs() <= 1 &&
          (rowOf(move.from) - rowOf(kingSq)).abs() <= 2) {
        reasons.add('تضعف حماية ملكك بتحريك البيدق الذي أمامه');
      }
    }

    if (r.classification == MoveClass.miss) {
      reasons.insert(0, 'كان لديك فوز واضح ولم تستغله');
    }

    if (reasons.isEmpty) {
      final pawns = (r.cpLoss / 100).toStringAsFixed(1);
      reasons.add(
          'تخسر حوالي $pawns بيدق من التقييم${r.replySan != null ? '، وأقوى رد للخصم هو ${r.replySan}' : ''}');
    }
    final bestPart =
        r.bestSan != null ? ' الأفضل كان: ${r.bestSan}.' : '';
    return '${reasons.join('، و')}.'
        '$bestPart';
  }
}

// ---------------- اللعب ضد بوت بمستويات صعوبة ----------------

class BotLevel {
  final String name;
  final int elo;
  final int skill;
  final int movetime;
  const BotLevel(this.name, this.elo, this.skill, this.movetime);
}

const botLevels = [
  BotLevel('مبتدئ', 400, 0, 150),
  BotLevel('سهل', 800, 3, 200),
  BotLevel('متوسط', 1200, 7, 300),
  BotLevel('قوي', 1600, 12, 450),
  BotLevel('خبير', 2000, 16, 650),
  BotLevel('أستاذ', 2400, 19, 900),
  BotLevel('أقصى قوة', 3200, 20, 1200),
];

class BotScreen extends StatefulWidget {
  const BotScreen({super.key});
  @override
  State<BotScreen> createState() => _BotScreenState();
}

class _BotScreenState extends State<BotScreen> {
  BotLevel level = botLevels[2];
  bool playerWhite = true;
  bool started = false;
  Position pos = Position.start();
  List<Position> positions = [Position.start()];
  List<Move> moves = [];
  List<String> sans = [];
  int? selected;
  bool thinking = false;
  bool gameOver = false;
  String status = '';
  int? hintFrom;
  int? hintTo;
  bool showEval = true;
  int evalCp = 0;

  bool get playerTurn => pos.white == playerWhite && !gameOver;

  void _start() {
    setState(() {
      pos = Position.start();
      positions = [pos];
      moves = [];
      sans = [];
      selected = null;
      gameOver = false;
      started = true;
      status = playerWhite ? 'دورك، العب بالأبيض' : 'البوت يبدأ بالأبيض';
      hintFrom = null;
      hintTo = null;
      evalCp = 0;
    });
    if (!playerWhite) _botMove();
  }

  String _resultText() {
    if (pos.legalMoves().isEmpty) {
      if (pos.inCheck(pos.white)) {
        return pos.white == playerWhite
            ? 'خسرت بالمات'
            : 'فزت بالمات، أحسنت!';
      }
      return 'تعادل بالجمود';
    }
    return '';
  }

  Future<void> _afterMove() async {
    SoundService.forMove(_asGame(), moves.length - 1);
    final result = _resultText();
    if (result.isNotEmpty) {
      setState(() {
        gameOver = true;
        status = result;
      });
      SoundService.play('end');
      return;
    }
    _updateEval();
    if (!playerTurn) await _botMove();
  }

  GameData _asGame() {
    final game = GameData();
    game.white = playerWhite ? 'أنت' : 'البوت ${level.elo}';
    game.black = playerWhite ? 'البوت ${level.elo}' : 'أنت';
    game.whiteElo = playerWhite ? '' : '${level.elo}';
    game.blackElo = playerWhite ? '${level.elo}' : '';
    game.positions = positions;
    game.moves = moves;
    game.sans = sans;
    if (pos.legalMoves().isEmpty && pos.inCheck(pos.white)) {
      game.result = pos.white ? '0-1' : '1-0';
    } else if (gameOver) {
      game.result = '1/2-1/2';
    }
    return game;
  }

  Future<void> _updateEval() async {
    if (!showEval) return;
    final result =
        await EngineService.instance.bestMove(pos.fen(), pos.white, 12, 0);
    if (mounted && result?.cp != null) {
      setState(() => evalCp = result!.cp!);
    }
  }

  Future<void> _botMove() async {
    if (gameOver) return;
    setState(() {
      thinking = true;
      status = 'البوت يفكر...';
    });
    Move? move;
    if (level.elo <= 800) {
      move = pos.bestMoveBuiltin(2, blunder: level.elo <= 400);
    } else {
      final result = await EngineService.instance
          .botMove(pos.fen(), pos.white, level);
      move = result?.uci == null ? null : pos.moveFromUci(result!.uci!);
      move ??= pos.bestMoveBuiltin(3);
    }
    if (!mounted || move == null) return;
    setState(() {
      sans.add(pos.san(move!));
      moves.add(move);
      pos = pos.apply(move);
      positions.add(pos);
      thinking = false;
      hintFrom = null;
      hintTo = null;
      status = 'دورك';
    });
    await _afterMove();
  }

  Future<void> _playerMove(int from, int to) async {
    if (!playerTurn || thinking) return;
    final candidates = pos
        .legalMoves()
        .where((m) => m.from == from && m.to == to)
        .toList();
    if (candidates.isEmpty) return;
    var move = candidates.first;
    if (candidates.length > 1) {
      final promo = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('اختر قطعة الترقية'),
          content: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              for (final p in ['q', 'r', 'b', 'n'])
                IconButton(
                  iconSize: 44,
                  onPressed: () => Navigator.pop(context, p),
                  icon: Text(
                    pieceGlyphs[p.toUpperCase()]!,
                    style: TextStyle(
                        color: playerWhite
                            ? Colors.white
                            : const Color(0xFF141414)),
                  ),
                ),
            ],
          ),
        ),
      );
      if (promo == null) return;
      move = candidates.firstWhere((m) => m.promo == promo,
          orElse: () => candidates.first);
    }
    setState(() {
      sans.add(pos.san(move));
      moves.add(move);
      pos = pos.apply(move);
      positions.add(pos);
      selected = null;
      hintFrom = null;
      hintTo = null;
    });
    await _afterMove();
  }

  Future<void> _hint() async {
    final result =
        await EngineService.instance.bestMove(pos.fen(), pos.white, 14, 0);
    final move =
        result?.uci == null ? null : pos.moveFromUci(result!.uci!);
    if (move != null && mounted) {
      setState(() {
        hintFrom = move.from;
        hintTo = move.to;
        status = 'تلميح: ${pos.san(move)}';
      });
    }
  }

  void _undo() {
    if (moves.length < 2 || thinking) return;
    setState(() {
      for (int i = 0; i < 2; i++) {
        moves.removeLast();
        sans.removeLast();
        positions.removeLast();
      }
      pos = positions.last;
      gameOver = false;
      selected = null;
      status = 'دورك';
    });
  }

  Future<void> _analyzeGame() async {
    if (moves.isEmpty) return;
    final game = _asGame();
    var done = 0;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('جار تحليل المباراة'),
        content: StatefulBuilder(
          builder: (context, setLocal) {
            Future.delayed(const Duration(milliseconds: 300), () {
              if (context.mounted) setLocal(() {});
            });
            return Text('تم تحليل $done من ${game.positions.length} وضعا');
          },
        ),
      ),
    );
    final reviewed = await ReviewAnalyzer.analyze(
      game,
      onProgress: (d, total) => done = d,
      isCancelled: () => false,
    );
    if (!mounted) return;
    Navigator.pop(context);
    Navigator.push(
      context,
      MaterialPageRoute(
          builder: (_) => SummaryScreen(game: game, reviewed: reviewed)),
    );
  }

  String _captured(bool byWhite) {
    const start = {'P': 8, 'N': 2, 'B': 2, 'R': 2, 'Q': 1};
    final counts = <String, int>{};
    for (final piece in pos.b) {
      if (piece.isEmpty) continue;
      if (isWhitePiece(piece) != byWhite) {
        counts[piece.toUpperCase()] =
            (counts[piece.toUpperCase()] ?? 0) + 1;
      }
    }
    final glyphs = StringBuffer();
    for (final type in ['Q', 'R', 'B', 'N', 'P']) {
      final missing = (start[type] ?? 0) - (counts[type] ?? 0);
      for (int i = 0; i < missing; i++) {
        glyphs.write(pieceGlyphs[type]);
      }
    }
    return glyphs.toString();
  }

  @override
  Widget build(BuildContext context) {
    if (!started) {
      return Scaffold(
        appBar: AppBar(title: const Text('العب ضد بوت')),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(Icons.smart_toy, size: 64, color: greenColor),
              const SizedBox(height: 14),
              const Text('اختر مستوى البوت',
                  textAlign: TextAlign.center,
                  style:
                      TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
              const SizedBox(height: 12),
              for (final l in botLevels)
                Card(
                  color: level == l ? greenColor : cardColor,
                  child: ListTile(
                    title: Text('${l.name}  •  ${l.elo}',
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 17)),
                    trailing: level == l
                        ? const Icon(Icons.check_circle, color: Colors.white)
                        : null,
                    onTap: () => setState(() => level = l),
                  ),
                ),
              const SizedBox(height: 16),
              const Text('العب بـ',
                  textAlign: TextAlign.center,
                  style:
                      TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  ChoiceChip(
                    label: const Text('الأبيض'),
                    selected: playerWhite,
                    onSelected: (_) => setState(() => playerWhite = true),
                  ),
                  const SizedBox(width: 10),
                  ChoiceChip(
                    label: const Text('الأسود'),
                    selected: !playerWhite,
                    onSelected: (_) => setState(() => playerWhite = false),
                  ),
                ],
              ),
              const SizedBox(height: 22),
              ElevatedButton.icon(
                onPressed: _start,
                icon: const Icon(Icons.play_arrow),
                label: const Text('ابدأ اللعب',
                    style: TextStyle(fontSize: 19)),
                style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16)),
              ),
            ],
          ),
        ),
      );
    }
    final targets = selected == null
        ? <int>{}
        : pos
            .legalMoves()
            .where((m) => m.from == selected)
            .map((m) => m.to)
            .toSet();
    final lastMove = moves.isEmpty ? null : moves.last;
    return Scaffold(
      appBar: AppBar(
        title: Text('بوت ${level.name} • ${level.elo}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.restart_alt),
            tooltip: 'مباراة جديدة',
            onPressed: () => setState(() => started = false),
          ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('البوت ${level.elo}',
                      style: const TextStyle(fontWeight: FontWeight.bold)),
                  Text(_captured(!playerWhite),
                      style: const TextStyle(fontSize: 18)),
                ],
              ),
            ),
            const SizedBox(height: 6),
            if (showEval) HorizontalEvalBar(cp: evalCp),
            ChessBoard(
              pos: pos,
              flipped: !playerWhite,
              selected: selected,
              targets: targets,
              lastFrom: lastMove?.from,
              lastTo: lastMove?.to,
              hintFrom: hintFrom,
              hintTo: hintTo,
              capturedPiece: moves.length >= 2
                  ? positions[positions.length - 2].b[lastMove!.to]
                  : '',
              onTap: (sq) {
                if (!playerTurn || thinking) return;
                if (selected != null && targets.contains(sq)) {
                  _playerMove(selected!, sq);
                } else if (pos.b[sq].isNotEmpty &&
                    isWhitePiece(pos.b[sq]) == playerWhite) {
                  setState(() => selected = sq);
                }
              },
              onDragMove: (from, to) {
                if (pos.b[from].isNotEmpty &&
                    isWhitePiece(pos.b[from]) == playerWhite) {
                  _playerMove(from, to);
                }
              },
            ),
            if (showEval) HorizontalEvalBar(cp: evalCp),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text('أنت',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                  Text(_captured(playerWhite),
                      style: const TextStyle(fontSize: 18)),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Text(status,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 17)),
            if (thinking)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Center(
                    child: SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(strokeWidth: 2))),
              ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  OutlinedButton.icon(
                    onPressed: playerTurn && !thinking ? _hint : null,
                    icon: const Icon(Icons.lightbulb_outline),
                    label: const Text('تلميح'),
                  ),
                  OutlinedButton.icon(
                    onPressed: moves.length >= 2 && !thinking ? _undo : null,
                    icon: const Icon(Icons.undo),
                    label: const Text('تراجع'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () =>
                        setState(() => showEval = !showEval),
                    icon: Icon(showEval
                        ? Icons.visibility_off
                        : Icons.visibility),
                    label: Text(showEval ? 'إخفاء التقييم' : 'إظهار التقييم'),
                  ),
                  if (!gameOver)
                    OutlinedButton.icon(
                      onPressed: () => setState(() {
                        gameOver = true;
                        status = 'استسلمت. فاز البوت';
                      }),
                      icon: const Icon(Icons.flag),
                      label: const Text('استسلام'),
                    ),
                  if (moves.isNotEmpty)
                    ElevatedButton.icon(
                      onPressed: _analyzeGame,
                      icon: const Icon(Icons.analytics),
                      label: const Text('حلل المباراة'),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (int i = 0; i < sans.length; i++)
                    Chip(
                      label: Text(
                          '${i ~/ 2 + 1}${i % 2 == 0 ? '.' : '...'} ${sans[i]}'),
                      visualDensity: VisualDensity.compact,
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
// ---------------- كتاب الدروس داخل التطبيق ----------------
class BookTopic { final String title; final String intro; final String fen; final String from; final String to; final List<String> points;
 const BookTopic(this.title,this.intro,this.fen,this.from,this.to,this.points); }
const bookTopics = <BookTopic>[
BookTopic('الافتتاح الإيطالي: خط c3 وd4','بعد c3 حضر كسر الوسط بـ d4، فإذا أخذ الأسود بيدق e4 استعدته بالقلعة أو الوزير مع تطور سريع.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/2P2N2/PP1P1PPP/RNBQK2R b KQkq - 0 4','d2','d4',['بيت قبل فتح الوسط إن أمكن','لا تأخذ على e5 بلا حساب','هدفك وسط قوي وهجوم على f7']),
BookTopic('الإيطالي الهادئ: d3','خط d3 أهدأ وأسلم: طور، بيت، ثم حضر c3 وd4 أو نقلة الحصان إلى g3 عبر d2 وf1.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/3P1N2/PPP2PPP/RNBQK2R b KQkq - 0 4','c2','c3',['مناسب ضد Nf6','تجنب التعقيد المبكر','ابن ببطء ثم اكسر الوسط']),
BookTopic('دفاع الأسود ضد الإيطالي','بالأسود طور الحصان إلى f6، بيت، والعب d6 ثم حضر كسر d5 أو c6 وd5.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','g8','f6',['لا تأخذ e4 مبكرا بلا داع','احم f7 دائما','اكسر الوسط بعد التطور']),
BookTopic('افتتاح لندن بالأبيض','لندن نظام ثابت: فيل إلى f4، بيادق d4 وe3 وc3، حصانان إلى f3 وd2، ثم بيت وهاجم جناح الملك.','rnbqkbnr/ppp2ppp/4p3/3p4/3P1B2/8/PPP1PPPP/RN1QKBNR b KQkq - 1 3','e2','e3',['سهل التعلم ضد أغلب الدفاعات','احذر ...Qb6 يضغط b2','خطتك e4 أو h4 في الوقت المناسب']),
BookTopic('دفاع كارو كان','كارو كان دفاع صلب: c6 ثم d5، طور الفيل خارج سلسلة البيادق وبيت بأمان.','rnbqkbnr/pp2pppp/2p5/3p4/3PP3/8/PPP2PPP/RNBQKBNR w KQkq - 0 3','e4','d5',['بنية بيادق سليمة','طور فيل c8 قبل e6','اكسر بـ c5 في وسط اللعب']),
BookTopic('الدفاع الفرنسي','الفرنسي يبني سلسلة بيادق ويكسر الوسط بـ c5 وf6، وعيبه فيل c8 المحبوس.','rnbqkbnr/pppp1ppp/4p3/8/3PP3/8/PPP2PPP/RNBQKBNR w KQkq - 0 2','d4','d5',['هاجم قاعدة السلسلة','طور الفيل عبر b7 أو d7','لا تفتح الوسط قبل التطور']),
BookTopic('الدفاع الاسكندنافي','اسكندنافي بسيط: d5 فورا، استعد بالوزير أو الحصان، طور وبيت، واحذر خروج الوزير المبكر.','rnbqkbnr/ppp1pppp/8/3p4/3PP3/8/PPP2PPP/RNBQKBNR w KQkq - 0 2','e4','d5',['طور بلا مطاردة للوزير','بيت قصيرا غالبا','اكسر بـ c5 لاحقا']),
BookTopic('الصقلي للمبتدئ','الصقلي حاد ومعقد، للمبتدئ العب d4 وطور طبيعيا أو تجنبه بـ c3 لبناء وسط هادئ.','rnbqkbnr/pp1ppppp/8/2p5/3PP3/8/PPP2PPP/RNBQKBNR w KQkq - 0 2','g1','f3',['لا تحفظ خطوطا طويلة','طور وبيت أولا','احذر ضعف d5']),
BookTopic('غامبت الملكة','عرض بيدق c4 لجذب بيدق الوسط، الهدف سيطرة على الوسط وتطور سريع لا استعادة البيدق فورا.','rnbqkbnr/ppp1pppp/8/3p4/2PP4/8/PP2PPPP/RNBQKBNR b KQkq - 0 2','d5','c4',['طور الحصان إلى f3 وc3','لا تطارد البيدق بوزيرك','اكسر بـ e4 لاحقا']),
BookTopic('دفاع الملك الهندي فكرة','الأسود يسمح بوسط أبيض كبير ثم يكسره بـ e5 أو c5 ويهاجم جناح الملك.','rnbqkb1r/pppppp1p/5np1/8/2PP4/2N5/PP2PPPP/R1BQKBNR w KQkq - 0 3','e2','e4',['بيت مبكرا','حضر كسر الوسط','هجومك على جناح الملك']),
BookTopic('الشوكة بالحصان تمارين','ابحث عن مربع يهاجم منه الحصان الملك وقطعة قيمة معا، وغالبا بعد كش.','4k3/8/8/3q4/8/8/4N3/4K3 w - - 0 1','e2','f4',['افحص كل كش بالحصان','الهدفان على لون واحد غالبا','اجذب الملك أولا']),
BookTopic('الربط المطلق والنسبي','الربط المطلق أمام الملك لا يتحرك، والنسبي أمام قطعة قيمة يتحرك بخسارة.','4k3/8/8/8/8/8/4r3/4K2R w - - 0 1','h1','h8',['هاجم القطعة المربوطة ببيدق','زد المهاجمين عليها','اكسر الربط بحماية إضافية']),
BookTopic('السيخ والهجوم المكشوف','اكشف هجوم القلعة بتحريك الحصان مع تهديد ثان، فيضطر الخصم لخسارة مادة.','4k3/8/8/8/8/8/4N3/4R1K1 w - - 0 1','e2','g3',['الكش المكشوف أقوى','حرك القطعة الكاشفة بتهديد','احسب رد الملك أولا']),
BookTopic('إبعاد المدافع','إذا كان مدافع واحد يحمي مربعا حيويا، اهاجمه أو ضح لتجبره على الترك.','r3k2r/ppp2ppp/8/8/2B5/8/PPP2PPP/R3K2R w KQkq - 0 1','c4','f7',['حدد المدافع الوحيد','ضحية صغيرة تفتح الطريق','تابع بكش أو مات']),
BookTopic('الاستدراج إلى الوسط','اجذب الملك إلى مربع مكشوف بكش أو تضحية، ثم تابع بقطعك النشيطة.','4k3/8/8/8/8/8/5PPP/6K1 w - - 0 1','g2','g4',['الملك في الوسط هدف','افتح الخطوط نحوه','لا تعطه وقتا للهرب']),
BookTopic('القطعة المثقلة','مدافع يحمي هدفين يسقط أحدهما حتما إذا هاجمت الهدفين معا.','r2q1rk1/ppp2ppp/2n5/3pp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','c4','d5',['ابحث عن مهمتين لقطعة واحدة','هاجم الهدف الأضعف أولا','بدل لتخفيف الدفاع']),
BookTopic('النقلة الوسيطة','قبل استعادة قطعة، العب كشا مفاجئا يغير ترتيب النقلات لصالحك.','r1bqk2r/pppp1ppp/2n2n2/2b1p3/2B1P3/2NP1N2/PPP2PPP/R1BQK2R w KQkq - 4 4','c4','f7',['افحص الكش قبل الأخذ','قد تربح بيدقا إضافيا','احذر كش الخصم الوسيط أيضا']),
BookTopic('مات الصف الأخير تدريب','ملك خلف بيادقه بلا منفذ يسقط بقلعة أو وزير على الصف الأخير.','6k1/5ppp/8/8/8/8/8/3R2K1 w - - 0 1','d1','d8',['اصنع منفذا h3 مبكرا','احم صفك الأخير بقلعة','ضح على f7 لفتح الصف']),
BookTopic('مات أناستازيا والعربي','حصان وقلعة يتعاونان على حافة الرقعة: الحصان يغطي منافذ الهرب والقلعة تمات.','7k/8/6N1/8/8/8/8/6RK w - - 0 1','g1','g8',['احفظ النمط لا النقلات','ابحث عنه قرب الزوايا','ضحية على h7 تفتحه']),
BookTopic('مات بودين والأسقفين','فيلان متقاطعان يماتان ملكا في الوسط بعد فتح قطر بضحية.','2kr3r/ppp2ppp/8/8/2B5/8/PPP2PPP/R3K2R w KQ - 0 1','c4','a6',['افتح القطرين معا','الملك في الوسط ضعيف','تابع بقلعة إن لزم']),
BookTopic('هجوم على h7','تضحية الفيل على h7 تنجح إذا تبعها حصان إلى g5 ووزير إلى h5 وملك مكشوف.','r1bq1rk1/ppp2ppp/2n5/3pp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','c4','d5',['احسب دفاع الحصان f6','لا تضح بلا متابعة','افتح عمود h بالبيدق']),
BookTopic('القطع النشيطة','حسن أسوأ قطعة عندك كل نقلة، فالقطعة الخاملة كأنها غير موجودة.','r3k2r/ppp2ppp/2n5/3pp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','c1','g5',['ابحث عن مربع أمامي للحصان','الفيل على قطر طويل','القلعة على عمود مفتوح']),
BookTopic('العمود المفتوح والصف السابع','احتل العمود المفتوح بالقلعة، وادخل الصف السابع لتهاجم البيادق وتحبس الملك.','r4rk1/ppp2ppp/8/8/8/8/PPP2PPP/R4RK1 w - - 0 1','a1','d1',['ضاعف القلاع على العمود','الصف السابع يساوي بيدقا','بدل القلاع بحذر']),
BookTopic('البيدق السالك','ادعم البيدق السالك بالقلعة من خلفه وادفعه عندما ينشغل الخصم بحصاره.','8/8/8/3k4/8/3PK3/8/3R4 w - - 0 1','d3','d4',['القلعة خلف البيدق','الملك يرافقه في النهاية','اصنع سالكا بعيدا عن الملك']),
BookTopic('الفيل الجيد والرديء','الفيل المحبوس خلف بيادقه رديء، بدله أو افتح قطره بكسر بيدقي.','r1bq1rk1/ppp2ppp/2np1n2/4p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','c1','e3',['ضع البيادق على لون معاكس لفيلك','بدل الفيل الرديء بحصان نشيط','اكسر الوسط لفتحه']),
BookTopic('الحصان في المقدمة','حصان على مربع أمامي لا يطرد ببيدق يساوي قلعة تقريبا في وسط اللعب.','r1bq1rk1/ppp2ppp/2n5/3Np3/2B1P3/8/PPP2PPP/R1BQ1RK1 w - - 0 1','d5','f6',['ابحث عن ثقب في بنية الخصم','ادعم الحصان ببيدق','بدله فقط بمكسب واضح']),
BookTopic('نهاية ملك وبيدق','قاعدة المربع والمعارضة تحسمان نهاية البيدق الواحد، والملك أمام بيدقه يكسب غالبا.','8/8/8/8/4P3/8/8/4K2k w - - 0 1','e4','e5',['ملكك أمام البيدق','خذ المعارضة','احذر الجمود عند الترقية']),
BookTopic('نهاية القلعة الأساسية','فعل الملك، ضع القلعة خلف السالك، واقطع ملك الخصم عن البيدق بقلعتك.','8/8/8/3k4/8/3PK3/8/3R4 w - - 0 1','e3','e4',['القلعة خلف السالك دائما','اقطع الملك عموديا','لا تعط كشا بلا هدف']),
BookTopic('مات الوزير والقلعة','ادفع الملك للحافة، قرب ملكك، ثم مات مدعوما، واحذر الجمود قبل النقلة الأخيرة.','7k/8/6K1/8/8/8/8/7Q w - - 0 1','h1','h7',['قلص مربعات الملك تدريجيا','ملكك يغطي المنافذ','اترك مربع هرب حتى المات']),
BookTopic('نهاية فيل ضد حصان','الفيل أفضل في الوضع المفتوح والبيادق على الجهتين، والحصان أفضل في الوضع المغلق.','8/8/3k4/8/3B4/3NK3/8/8 w - - 0 1','d4','e5',['افتح الوضع لفيلك','أغلقه لحصانك','ثبت بيادق الخصم على لون فيلك']),
BookTopic('إدارة الوقت','العب الافتتاح المعروف بسرعة وادخر وقتك للحظات الحاسمة والتكتيك.','rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 2','g1','f3',['لا تحرق وقتك في نقلات بديهية','فكر في وقت الخصم أيضا','في ضيق الوقت بسط الوضع']),
BookTopic('فحص الأخطاء قبل النقلة','ثلاثة أسئلة: ما تهديد الخصم؟ هل قطعتي محمية؟ هل توجد نقلة قسرية أفضل؟','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','e1','g1',['افحص كل كش وأخذ للخصم','لا تترك قطعة معلقة','بيت قبل أن يفتح الوسط']),
BookTopic('مباراة نموذجية: خطة هادئة','طور، بيت، حسن أسوأ قطعة، ثم اكسر الوسط عندما تصبح قطعك جاهزة، هذا هو اللعب الصحيح.','r1bq1rk1/ppp2ppp/2np1n2/4p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','a2','a4',['لا هجوم بلا تطور كامل','اكسر حيث أنت أقوى','بدل عندما تتقدم ماديا']),
BookTopic('مباراة نموذجية: هجوم على الملك','اجمع ثلاث قطع مهاجمة على جناح الملك قبل أي تضحية، وافتح خطا واحدا على الأقل.','r1bq1rk1/ppp2ppp/2n5/3pp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','f3','g5',['مهاجمون أكثر من المدافعين','افتح عمودا أو قطرا','لا تسحب قطعك بعد بدء الهجوم']),
BookTopic('الدفاع الهادئ','عند الهجوم عليك بدل المهاجمين، اصنع منفذا لملكك، وابحث عن كسر مضاد في الوسط.','r1bq1rk1/ppp2ppp/2np1n2/4p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 b - - 0 1','c8','e6',['بدل الوزير المهاجم','لا تضعف بيادق ملكك','رد بكسر وسط مضاد']),
BookTopic('خطة أسبوعية للتدريب','يومان تكتيك، يومان مباريات سريعة مع تحليل، يوم نهايات، يوم افتتاحك، ويوم راحة.','rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1','e2','e4',['حلل كل مباراة خسرتها','ألغاز يومية قصيرة','ثبت افتتاحا واحدا لكل لون']),
BookTopic('أخطاء تصنيف 300 الشائعة','قطع معلقة، مات في نقلة لا ترى، ووزير يخرج مبكرا: إصلاح هذه الثلاثة يرفعك مئات النقاط.','rnb1kbnr/pppp1ppp/8/4p3/4Pq2/5N2/PPPP1PPP/RNBQKB1R w KQkq - 0 3','f3','e5',['افحص المات قبل كل نقلة','احم كل قطعة تتحرك','طور قبل الهجوم']),
BookTopic('من 300 إلى 800','الطريق: افتتاح واحد ثابت، تكتيك يومي، تحليل أخطائك، ومباريات عشر دقائق لا أسرع.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','c2','c3',['لا تغير افتتاحك كل أسبوع','العب ضد من هم أعلى قليلا','راجع أخطاءك لا انتصاراتك']),
BookTopic('تمارين مات في نقلتين','حل على الرقعة: مات الصف الأخير، ثم مات السلم، ثم المات المخنوق، واكتب الحل قبل النظر.','6k1/5ppp/8/8/8/8/8/3R2K1 w - - 0 1','d1','d8',['ابحث عن الكش أولا','كل رد للملك محسوب','النمط يسبق الحساب']),
BookTopic('الخلاصة والخطوة التالية','أنت الآن تعرف الأساس كاملا: افتتاح ثابت، تكتيك، خطط، نهايات، وفحص أخطاء. طبق درسا واحدا كل يوم.','r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R b KQkq - 3 3','e1','g1',['درس واحد يوميا','حلل مبارياتك بالتطبيق','عد لهذا الكتاب بعد شهر']),
BookTopic('عادات اللاعب الجيد','الفكرة المركزية عند المدربين الحديثين: الفوز يبدأ بعادات ثابتة، تطور سريع، ملك آمن، وقطع محمية، قبل أي خطة معقدة.','rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 2','g1','f3',['طور قطعة جديدة كل نقلة في الافتتاح','بيت قبل نقلة العاشرة','لا تترك قطعة بلا حماية']),
BookTopic('قاعدة النقلات الثلاث','قبل اللعب افحص ثلاث طبقات: كش الخصم، أخذه، وتهديده، ثم اختر نقلتك.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','e1','g1',['الكش أولا دائما','الأخذ ثانيا','التهديد الصامت أخطرها']),
BookTopic('الافتتاح: الوسط أولا','من يسيطر على الوسط يتحرك بحرية أكبر، لذلك تبدأ المباراة ببيدق وسط وحصانين نحوه.','rnbqkbnr/pppp1ppp/8/4p3/3PP3/8/PPP2PPP/RNBQKBNR b KQkq - 0 2','d4','d5',['e4 أو d4 في البداية','الحصانان قبل الفيلين غالبا','لا تدفع بيادق الأجنحة مبكرا']),
BookTopic('الافتتاح: لا تكرر القطعة','تحريك القطعة نفسها مرتين في الافتتاح يهدي الخصم وقتا مجانيا لتطوير قطعه.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','b1','c3',['كل نقلة قطعة جديدة','الوزير آخر من يخرج','المطاردة بالبيادق تكسب وقتا']),
BookTopic('ريبرتوار أبيض بسيط','ثبت افتتاحا واحدا بالأبيض: الإيطالي، واعرف خططه الثلاثة بدل حفظ عشرين خطا.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','c2','c3',['c3 ثم d4 لكسر الوسط','d3 للهدوء','بيت وحسن أسوأ قطعة']),
BookTopic('ريبرتوار أسود بسيط','بالأسود اختر دفاعا واحدا ضد e4 وآخر ضد d4، وكررهما حتى تفهم خططهما.','rnbqkbnr/pp2pppp/2p5/3p4/3PP3/8/PPP2PPP/RNBQKBNR w KQkq - 0 3','e4','d5',['كارو كان ضد e4 صلب','d5 ضد d4 مباشر','طور وبيت ثم اكسر الوسط']),
BookTopic('التكتيك: القطعة المعلقة','أغلب مباريات المبتدئين تحسم بقطعة معلقة، ابحث عنها عند الخصم واحم قطعك منها.','rnb1kbnr/pppp1ppp/8/4p3/4Pq2/5N2/PPPP1PPP/RNBQKB1R w KQkq - 0 3','f3','e5',['افحص كل قطعة بلا مدافع','هاجمها بأرخص قطعة','بعد نقلتك تأكد من حمايتها']),
BookTopic('التكتيك: الكش المزدوج','كش من قطعتين معا يجبر الملك على التحرك، فلا ينفع حجب ولا أخذ.','4k3/8/8/8/8/8/4N3/4R1K1 w - - 0 1','e2','g3',['ابحث عنه عند فتح خط','الملك يتحرك حتما','تابعه بأخذ مجاني']),
BookTopic('التكتيك: التضحية على h7','فيل يضحي على h7 وحصان يقفز g5 ووزير يأتي h5: نمط هجومي كلاسيكي بشروط واضحة.','r1bq1rk1/ppp2ppp/2n5/3pp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','c4','d5',['حصان جاهز للقفز','وزير يصل h5 بسرعة','لا مدافع على h7']),
BookTopic('التكتيك: فتح الخطوط','افتح عمودا أو قطرا نحو الملك بكسر بيدقي أو تضحية، فالقطع الثقيلة تدخل بعدها.','r3k2r/ppp2ppp/8/8/2B5/8/PPP2PPP/R3K2R w KQkq - 0 1','c4','f7',['الكسر قبل الهجوم','قلعة خلف العمود المفتوح','الملك في الوسط يعاقب']),
BookTopic('الاستراتيجية: خطة من سطر','قبل كل نقلة قل خطتك في سطر: أحسن حصاني، أكسر الوسط، أهاجم جناح الملك.','r1bq1rk1/ppp2ppp/2np1n2/4p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','a2','a4',['بلا خطة نقلات عشوائية','الخطة تتغير مع الوضع','العب حيث أنت أقوى']),
BookTopic('الاستراتيجية: التبادل الصحيح','بدل عندما تتقدم ماديا أو عندما تكون قطعة الخصم أنشط من قطعتك، ولا تبدل مهاجميك بمدافعيه.','r3k2r/ppp2ppp/2n5/3pp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','c4','d5',['متقدم: بدل القطع لا البيادق','متأخر: ابق القطع وعقد','بدل أسوأ قطعة عندك']),
BookTopic('الاستراتيجية: البيادق تحدد الخطة','اتجاه سلسلة البيادق يشير إلى جناح هجومك، وقاعدتها هدف هجوم الخصم.','r1bq1rk1/ppp2ppp/2np1n2/4p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','f2','f4',['اهاجم قاعدة السلسلة','اكسر في اتجاه بيادقك','لا تخلق ضعفا بلا تعويض']),
BookTopic('النهاية: فعل الملك','في النهاية الملك قطعة قوية، قربه من الوسط ومن البيادق السالكة.','8/8/8/3k4/8/3PK3/8/3R4 w - - 0 1','e3','e4',['الملك إلى الوسط','رافق بيدقك السالك','خذ المعارضة']),
BookTopic('النهاية: القلعة النشيطة','قلعة نشيطة خلف سالك أو على الصف السابع تساوي بيدقا، والقلعة الخاملة تخسر النهاية.','8/8/8/3k4/8/3PK3/8/3R4 w - - 0 1','d1','d3',['خلف السالك دائما','اهاجم بيادق الخصم من الخلف','لا تحبس قلعتك دفاعا']),
BookTopic('النهاية: لا تستعجل','النهايات الرابحة تخسر بالاستعجال والجمود، قلص مربعات الملك بهدوء ثم مات.','7k/8/6K1/8/8/8/8/7Q w - - 0 1','h1','g2',['احذر الجمود','قرب الملك قبل المات','كش واحد محسوب يكفي']),
BookTopic('الأخطاء: الوزير المبكر','وزير يخرج مبكرا يطارد بالقطع الصغيرة، فتتطور قطع الخصم مجانا على حسابك.','rnb1kbnr/pppp1ppp/8/4p3/4Pq2/5N2/PPPP1PPP/RNBQKB1R w KQkq - 0 3','b1','c3',['الوزير بعد الحصانين والفيلين','لا تأخذ بيدقا بوزيرك مبكرا','عاقب وزير الخصم بالمطاردة']),
BookTopic('الأخطاء: نسيان التبييت','ملك في الوسط عندما يفتح الوسط يسقط بسرعة، بيت قبل أن يبدأ القتال.','r1bqk2r/pppp1ppp/2n2n2/2b1p3/2B1P3/2NP1N2/PPP2PPP/R1BQK2R w KQkq - 4 4','e1','g1',['بيت قبل نقلة العاشرة','لا تفتح الوسط وملكك فيه','اصنع منفذا بعد التبييت']),
BookTopic('الأخطاء: أخذ المسموم','بيدق مجاني ظاهريا قد يفتح خطا على ملكك أو يسقط قطعتك في فخ.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','f3','e5',['اسأل لماذا تركه الخصم','احسب رده بعد الأخذ','المادة لا تساوي ملكا مكشوفا']),
BookTopic('الوقت: العب على الساعة','ادخر وقتك للحظات الحاسمة، والعب النقلات المعروفة بسرعة دون تردد.','rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 2','g1','f3',['افتتاحك احفظ خطته لا نقلاته','فكر في وقت الخصم','بسط في ضيق الوقت']),
BookTopic('النفسية: بعد الخطأ','خطأ واحد لا ينهي المباراة، لكن الانهيار بعده ينهيها، العب النقلة الصحيحة التالية فقط.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','d2','d3',['تنفس وافحص من جديد','عقد الوضع وأنت متأخر','الخصم سيخطئ أيضا']),
BookTopic('تحليل مبارياتك أسبوعيا','راجع مباراة واحدة أسبوعيا بعمق: أول خطأ فادح، سببه، والدرس في سطر واحد.','r2q1rk1/ppp2ppp/2n1bn2/3pp3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','c1','g5',['ابحث عن النمط المتكرر','أعد لعب موضع الخطأ','تقدمك اختفاء خطأ متكرر']),
BookTopic('ألغاز يومية بذكاء','عشرة ألغاز مركزة يوميا أفضل من مئة بسرعة، اكتب الحل كاملا قبل تحريك أي قطعة.','6k1/5ppp/8/8/8/8/8/3R2K1 w - - 0 1','d1','d8',['احسب كل الردود','سم النمط بصوت عال','راجع الألغاز الفاشلة غدا']),
BookTopic('مباراة نموذجية: بناء هادئ','طور، بيت، حسن أسوأ قطعة، اكسر الوسط، ثم هاجم حيث تفوقت: تسلسل اللعب الصحيح كاملا.','r1bq1rk1/ppp2ppp/2np1n2/4p3/2B1P3/2NP1N2/PPP2PPP/R1BQ1RK1 w - - 0 1','a2','a4',['لا مرحلة قبل وقتها','كل نقلة تحسن شيئا','الكسر بعد الجاهزية']),
BookTopic('مباراة نموذجية: عقاب الخطأ','عندما يخطئ الخصم لا تستعجل، طور بمطاردة قطعه وافتح الوسط وملكه ما زال فيه.','rnb1kbnr/pppp1ppp/8/4p3/4Pq2/5N2/PPPP1PPP/RNBQKB1R w KQkq - 0 3','b1','c3',['طور مع تهديد','افتح الوسط ضد ملكه','اجمع المهاجمين قبل التضحية']),
BookTopic('تمارين: جد النقلة','تمرين شوكة، تمرين مات صف أخير، تمرين قطعة معلقة: حلها كتابة قبل قراءة أي حل.','4k3/8/8/3q4/8/8/4N3/4K3 w - - 0 1','e2','f4',['اكتب الحل كاملا','احسب رد الخصم','سم النمط']),
BookTopic('تمارين: نهاية عملية','العب هذه النهاية ضد البوت حتى الفوز ثلاث مرات، مرة بلا أخطاء.','8/8/8/3k4/8/3PK3/8/3R4 w - - 0 1','e3','e4',['الملك أولا','القلعة خلف السالك','لا كش بلا هدف']),
BookTopic('خطة 90 يوما','شهر عادات وافتتاح، شهر تكتيك ونهايات، شهر مباريات وتحليل، والتصنيف يتبع العادات لا العكس.','rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1','e2','e4',['ثبت ريبرتوارك','ألغاز كل يوم','حلل كل خسارة']),
BookTopic('قائمة فحص قبل المباراة','افتتاحي معروف، خطتي واضحة، فحص الأخطاء حاضر: ثلاث جمل قبل أول نقلة.','r1bqk1nr/pppp1ppp/2n5/2b1p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','e1','g1',['العب افتتاحك الثابت','افحص قبل كل نقلة','العب النقلة الصحيحة التالية']),
BookTopic('الخلاصة الكاملة','عادات ثابتة، افتتاح واحد، تكتيك يومي، نهايات أساسية، وتحليل أخطاء: هذه هي المعلومة كاملة بأسلوب آخر.','r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R b KQkq - 3 3','e1','g1',['طبق درسا واحدا يوميا','قارن تقدمك بعد شهر','عد للفصول عند الحاجة']),
];
class BookProgress {
  static Future<File> _file() async {
    final dir = Directory('/data/data/com.abdrahim.chess_review/files');
    try {
      await dir.create(recursive: true);
      return File('${dir.path}/book_done.json');
    } catch (_) {
      return File('${Directory.systemTemp.path}/book_done.json');
    }
  }

  static Future<Set<int>> load() async {
    try {
      final file = await _file();
      if (!await file.exists()) return {};
      return (jsonDecode(await file.readAsString()) as List)
          .map((e) => e as int)
          .toSet();
    } catch (_) {
      return {};
    }
  }

  static Future<void> save(Set<int> done) async {
    try {
      await (await _file()).writeAsString(jsonEncode(done.toList()));
    } catch (_) {}
  }
}

class BookScreen extends StatefulWidget {
  const BookScreen({super.key});
  @override
  State<BookScreen> createState() => _BookScreenState();
}

class _BookScreenState extends State<BookScreen> {
  Set<int> done = {};
  @override
  void initState() {
    super.initState();
    BookProgress.load().then((value) {
      if (mounted) setState(() => done = value);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('كتاب الدروس')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('أنجزت ${done.length} من ${allBookTopics.length} درسا',
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.bold)),
                const SizedBox(height: 8),
                LinearProgressIndicator(
                  value: allBookTopics.isEmpty
                      ? 0
                      : done.length / allBookTopics.length,
                  minHeight: 10,
                  color: greenColor,
                  backgroundColor: cardColor,
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              itemCount: allBookTopics.length,
              itemBuilder: (context, i) {
                final topic = allBookTopics[i];
                return Card(
                  margin:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                  child: ListTile(
                    leading: CircleAvatar(
                      backgroundColor:
                          done.contains(i) ? greenColor : cardColor,
                      child: done.contains(i)
                          ? const Icon(Icons.check, color: Colors.white)
                          : Text('${i + 1}'),
                    ),
                    title: Text(topic.title,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                    subtitle: Text(topic.intro,
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.chevron_left),
                    onTap: () async {
                      await Navigator.push(
                        context,
                        MaterialPageRoute(
                            builder: (_) => BookTopicScreen(index: i)),
                      );
                      final value = await BookProgress.load();
                      if (mounted) setState(() => done = value);
                    },
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class BookTopicScreen extends StatefulWidget {
  final int index;
  const BookTopicScreen({super.key, required this.index});
  @override
  State<BookTopicScreen> createState() => _BookTopicScreenState();
}

class _BookTopicScreenState extends State<BookTopicScreen> {
  late int index = widget.index;
  Set<int> done = {};
  @override
  void initState() {
    super.initState();
    BookProgress.load().then((value) {
      if (mounted) setState(() => done = value);
    });
  }

  int _sq(String name) =>
      (8 - int.parse(name[1])) * 8 + (name.codeUnitAt(0) - 97);

  @override
  Widget build(BuildContext context) {
    final topic = allBookTopics[index];
    final pos = Position.fromFen(topic.fen);
    return Scaffold(
      appBar: AppBar(title: Text('الدرس ${index + 1} من ${allBookTopics.length}')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(topic.title,
                  style: const TextStyle(
                      fontSize: 23, fontWeight: FontWeight.bold)),
            ),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(topic.intro,
                  style: const TextStyle(fontSize: 17, height: 1.6)),
            ),
            const SizedBox(height: 14),
            ChessBoard(
              pos: pos,
              flipped: false,
              hintFrom: topic.from.isEmpty ? null : _sq(topic.from),
              hintTo: topic.to.isEmpty ? null : _sq(topic.to),
              onTap: (_) {},
            ),
            const SizedBox(height: 14),
            for (final point in topic.points)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.check_circle,
                        color: greenColor, size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                        child: Text(point,
                            style:
                                const TextStyle(fontSize: 16, height: 1.5))),
                  ],
                ),
              ),
            const SizedBox(height: 18),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: ElevatedButton.icon(
                onPressed: () async {
                  setState(() {
                    if (done.contains(index)) {
                      done.remove(index);
                    } else {
                      done.add(index);
                    }
                  });
                  await BookProgress.save(done);
                },
                icon: Icon(done.contains(index)
                    ? Icons.check_circle
                    : Icons.radio_button_unchecked),
                label: Text(done.contains(index)
                    ? 'أنجزت هذا الدرس'
                    : 'علّم الدرس منجزا'),
                style: ElevatedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14)),
              ),
            ),
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: index > 0
                          ? () => setState(() => index--)
                          : null,
                      icon: const Icon(Icons.arrow_forward),
                      label: const Text('السابق'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: index < allBookTopics.length - 1
                          ? () => setState(() => index++)
                          : null,
                      icon: const Icon(Icons.arrow_back),
                      label: const Text('التالي'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
const trapTopics = <BookTopic>[
BookTopic('فخ الكبدة المقلية','في الإيطالي ضد Nf6: Ng5 يهاجم f7، فإذا أخذ الأسود بالبيدق على d5 ثم أخذت أنت، جاء Nxd5 فتضحي بالحصان على f7 ويسحب الملك إلى الوسط.','r1bqkb1r/pppp1ppp/2n2n2/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 4 4','f3','g5',['الخط: e4 e5 Nf3 Nc6 Bc4 Nf6 Ng5 d5 exd5 Nxd5 Nxf7','بالأسود تجنبه بـ Na5 بدل Nxd5','لا تدخله بلا حساب كامل']),
BookTopic('فخ نابليون','افتتاح نابليون Qf3 يهدد مات المدرسة على f7، ويسقط إذا دافع الأسود بـ Nf6 ثم طور بهدوء وعاقب الوزير المبكر.','rnbqkbnr/pppp1ppp/8/4p3/4P3/8/PPPP1PPP/RNBQKBNR w KQkq - 0 2','d1','f3',['التهديد Qxf7 مات','الدفاع Nf6 يكفي','لا تخرج وزيرك بهذه الطريقة']),
BookTopic('مات المدرسة والدفاع ضده','وزير وفيل يهاجمان f7 معا، الدفاع: طور الحصان إلى f6 وادفع g6 عند الحاجة ثم طارد الوزير.','rnbqkbnr/pppp1ppp/8/4p3/2B1P3/8/PPPP1PPP/RNBQK1NR w KQkq - 2 3','d1','h5',['Qh5 ثم Bc4 هو الخطر','Nf6 يغلق الباب','عاقب الوزير بالتطوير']),
BookTopic('فخ ليغال','تضحية الوزير الظاهرة: إذا أخذ الأسود الوزير بالفيل جاء مات بالحصانين والفيل في الوسط.','r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 3 3','f3','e5',['Nxe5 ثم Bxf7 وNd5 مات','بالأسود لا تأخذ الوزير','افحص المات قبل الأخذ الكبير']),
BookTopic('غامبت بلاكبيرن شيلينغ','الأسود يلعب Nd4 طعما، فإذا أخذت e5 بالحصان أو الفيل جاءت شوكة ومات على g2.','r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 3 3','f3','e5',['لا تأخذ بيدق e5 هنا','العب Nxd4 أو c3 بهدوء','الطعم يبدو مجانيا وهو فخ']),
BookTopic('غامبت إنجلند','ضد d4 يضحي الأسود ببيدق e5 ليجرك إلى فخ الوزير على b2 ومات بالفيل والحصان.','rnbqkbnr/pppp1ppp/8/8/3p4/8/PPP1PPPP/RNBQKBNR w KQkq - 0 2','d4','d5',['لا تأخذ على b2 بالقلعة','طور وبيت ورد البيدق','الطمع هنا يخسر المباراة']),
BookTopic('غامبت بودابست','حصان الأسود يقفز إلى e4 وg4 مطاردا فيلك، وإذا أخطأت سقطت قطعة بشوكة.','rnbqkbnr/pppp1ppp/8/8/2pP4/8/PP2PPPP/RNBQKBNR w KQkq - 0 2','d4','d5',['رد البيدق وتطور بهدوء','احذر شوكة الحصان على c2','بيت قبل مطاردة البيدق']),
BookTopic('غامبت ستافورد','الأسود يضحي ببيدق e5 ثم يهاجم بفيل وحصان على f2 وg4، فخ خطير على المبتدئين.','rnbqkbnr/pppp1ppp/8/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R b KQkq - 1 2','f3','e5',['بالأبيض العب d3 وطور','لا تأخذ الحصان بالبيدق بلا حساب','احم f2 دائما']),
BookTopic('فخ الفيل','في غامبت الملكة يبدو الفيل معلقا، فإذا أخذته سقط حصانك بشوكة الملك والقلعة.','r1bqkbnr/pppp1ppp/2n5/4p3/2B1P3/5N2/PPPP1PPP/RNBQK2R w KQkq - 3 3','f3','e5',['القطعة المعلقة قد تكون طعما','افحص الكش بعد الأخذ','الشوكة على c2 هي الخطر']),
BookTopic('فخ سفينة نوح','فيلك على b3 يحبس ببيادق a6 وb5 وc4 فيسقط، احسب منافذ الفيل قبل تثبيته.','r1bqkbnr/pp2pppp/2p5/3p4/3PP3/8/PPP2PPP/RNBQKBNR w KQkq - 0 3','e4','d5',['لا تثبت فيلا بلا منفذ','ادفع a4 لكسر الحصار','البيادق تحبس الفيل كما تحبس الملك']),
BookTopic('فخ صنارة الصيد','حصان يضحي على g4 ليفتح عمود h على ملكك بعد أخذ البيدق، هجوم كلاسيكي على التبييت.','rnbqkbnr/pppp1ppp/8/4p3/4P3/5N2/PPPP1PPP/RNBQKB1R b KQkq - 1 2','f3','g5',['لا تأخذ الحصان ببيدق h','ادفع h3 بحذر محسوب','افتح عمود h يعني مات قريب']),
BookTopic('فخ لاسكر في ألبين','بيدق الأسود المتقدم يرقى بفخ ترقية إلى حصان مع كش وشوكة تربح الوزير.','rnbqkbnr/ppp2ppp/8/3p4/2pP4/8/PP2PPPP/RNBQKBNR w KQkq - 0 3','e2','e3',['لا تأخذ البيدق بالفيل بلا حساب','احسب الترقية دائما','الشوكة بعد الترقية هي الفكرة']),
BookTopic('فخ مورتيمر في الإسباني','الأسود يطعم بيدق e5، فإذا أخذته بالحصان جاءت شوكة على d3 تربح الفيل.','r1bqkbnr/pppp1ppp/2n5/1B2p3/4P3/5N2/PPPP1PPP/RNBQK2R b KQkq - 3 3','f3','e5',['لا تأخذ e5 بالحصان هنا','العب d4 أو بيت أولا','الشوكة على d3 هي الفخ']),
BookTopic('الفخ السيبيري في الصقلي','وزير الأسود يخرج إلى a5 مع كش وفيل، فإذا أخطأت جاء مات على f2 بالوزير والحصان.','rnbqkbnr/pp1ppppp/8/2p5/4P3/5N2/PPPP1PPP/RNBQKB1R b KQkq - 1 2','f1','c4',['احم f2 بعد كل كش','لا تحبس ملكك بقطعك','طور الحصان إلى c3 بحذر']),
];
const allBookTopics = <BookTopic>[...allBookTopics, ...trapTopics];