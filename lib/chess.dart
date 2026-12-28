import 'dart:math';

// Chess core: board index 0 = a8, 63 = h1. Pieces: PNBRQK white, pnbrqk black.
bool isWhitePiece(String p) => p.isNotEmpty && p == p.toUpperCase();
int rowOf(int sq) => sq ~/ 8;
int colOf(int sq) => sq % 8;
String sqName(int sq) => '${'abcdefgh'[colOf(sq)]}${8 - rowOf(sq)}';
int parseSq(String s) =>
    (8 - int.parse(s[1])) * 8 + 'abcdefgh'.indexOf(s[0]);

class Move {
  final int from;
  final int to;
  final String promo; // '', 'q', 'r', 'b', 'n'
  const Move(this.from, this.to, [this.promo = '']);
  String get uci => '${sqName(from)}${sqName(to)}$promo';
  @override
  bool operator ==(Object other) =>
      other is Move && from == other.from && to == other.to && promo == other.promo;
  @override
  int get hashCode => from * 4096 + to * 8 + promo.hashCode;
}

class Position {
  List<String> b;
  bool white;
  Set<String> castle;
  int ep; // en passant target square, -1 if none
  int half;
  int full;

  Position(this.b, this.white, this.castle, this.ep, this.half, this.full);

  factory Position.start() => Position.fromFen(
      'rnbqkbnr/pppppppp/8/8/8/8/PPPPPPPP/RNBQKBNR w KQkq - 0 1');

  factory Position.fromFen(String fen) {
    final parts = fen.trim().split(RegExp(r'\s+'));
    final board = List<String>.filled(64, '');
    final rows = parts[0].split('/');
    for (int r = 0; r < 8 && r < rows.length; r++) {
      int c = 0;
      for (final ch in rows[r].split('')) {
        final n = int.tryParse(ch);
        if (n != null) {
          c += n;
        } else {
          if (c < 8) board[r * 8 + c] = ch;
          c++;
        }
      }
    }
    final white = parts.length < 2 || parts[1] != 'b';
    final castle = <String>{};
    if (parts.length > 2 && parts[2] != '-') castle.addAll(parts[2].split(''));
    final ep = (parts.length > 3 && parts[3] != '-') ? parseSq(parts[3]) : -1;
    final half = parts.length > 4 ? (int.tryParse(parts[4]) ?? 0) : 0;
    final full = parts.length > 5 ? (int.tryParse(parts[5]) ?? 1) : 1;
    return Position(board, white, castle, ep, half, full);
  }

  String fen() {
    final sb = StringBuffer();
    for (int r = 0; r < 8; r++) {
      int empty = 0;
      for (int c = 0; c < 8; c++) {
        final p = b[r * 8 + c];
        if (p.isEmpty) {
          empty++;
        } else {
          if (empty > 0) {
            sb.write(empty);
            empty = 0;
          }
          sb.write(p);
        }
      }
      if (empty > 0) sb.write(empty);
      if (r < 7) sb.write('/');
    }
    final cast = ['K', 'Q', 'k', 'q'].where(castle.contains).join();
    sb.write(' ${white ? 'w' : 'b'} ${cast.isEmpty ? '-' : cast} ');
    sb.write('${ep < 0 ? '-' : sqName(ep)} $half $full');
    return sb.toString();
  }

  Position copy() =>
      Position(List<String>.from(b), white, Set<String>.from(castle), ep, half, full);

  int kingSq(bool forWhite) => b.indexOf(forWhite ? 'K' : 'k');

  bool attacked(int sq, bool byWhite) {
    final r = rowOf(sq), c = colOf(sq);
    // Pawns: a white pawn attacking sq sits one row below it; black one row above.
    final pr = byWhite ? r + 1 : r - 1;
    if (pr >= 0 && pr < 8) {
      for (final dc in [-1, 1]) {
        final pc = c + dc;
        if (pc >= 0 && pc < 8 && b[pr * 8 + pc] == (byWhite ? 'P' : 'p')) {
          return true;
        }
      }
    }
    const knight = [
      [-2, -1], [-2, 1], [-1, -2], [-1, 2],
      [1, -2], [1, 2], [2, -1], [2, 1]
    ];
    for (final d in knight) {
      final nr = r + d[0], nc = c + d[1];
      if (nr >= 0 && nr < 8 && nc >= 0 && nc < 8 &&
          b[nr * 8 + nc] == (byWhite ? 'N' : 'n')) return true;
    }
    for (int dr = -1; dr <= 1; dr++) {
      for (int dc = -1; dc <= 1; dc++) {
        if (dr == 0 && dc == 0) continue;
        final nr = r + dr, nc = c + dc;
        if (nr >= 0 && nr < 8 && nc >= 0 && nc < 8 &&
            b[nr * 8 + nc] == (byWhite ? 'K' : 'k')) return true;
      }
    }
    const straight = [[-1, 0], [1, 0], [0, -1], [0, 1]];
    const diag = [[-1, -1], [-1, 1], [1, -1], [1, 1]];
    for (final d in straight) {
      int nr = r + d[0], nc = c + d[1];
      while (nr >= 0 && nr < 8 && nc >= 0 && nc < 8) {
        final p = b[nr * 8 + nc];
        if (p.isNotEmpty) {
          if (isWhitePiece(p) == byWhite &&
              (p.toUpperCase() == 'R' || p.toUpperCase() == 'Q')) return true;
          break;
        }
        nr += d[0];
        nc += d[1];
      }
    }
    for (final d in diag) {
      int nr = r + d[0], nc = c + d[1];
      while (nr >= 0 && nr < 8 && nc >= 0 && nc < 8) {
        final p = b[nr * 8 + nc];
        if (p.isNotEmpty) {
          if (isWhitePiece(p) == byWhite &&
              (p.toUpperCase() == 'B' || p.toUpperCase() == 'Q')) return true;
          break;
        }
        nr += d[0];
        nc += d[1];
      }
    }
    return false;
  }

  bool inCheck(bool forWhite) {
    final k = kingSq(forWhite);
    return k >= 0 && attacked(k, !forWhite);
  }

  List<Move> pseudoMoves() {
    final moves = <Move>[];
    for (int sq = 0; sq < 64; sq++) {
      final p = b[sq];
      if (p.isEmpty || isWhitePiece(p) != white) continue;
      final r = rowOf(sq), c = colOf(sq);
      final type = p.toUpperCase();
      void add(int to, [String promo = '']) => moves.add(Move(sq, to, promo));
      bool freeOrEnemy(int to) =>
          b[to].isEmpty || isWhitePiece(b[to]) != white;

      if (type == 'P') {
        final dir = white ? -1 : 1;
        final startRow = white ? 6 : 1;
        final promoRow = white ? 0 : 7;
        final oneR = r + dir;
        if (oneR >= 0 && oneR < 8) {
          final one = oneR * 8 + c;
          if (b[one].isEmpty) {
            if (oneR == promoRow) {
              for (final pr in ['q', 'r', 'b', 'n']) add(one, pr);
            } else {
              add(one);
              if (r == startRow) {
                final two = (r + 2 * dir) * 8 + c;
                if (b[two].isEmpty) add(two);
              }
            }
          }
          for (final dc in [-1, 1]) {
            final nc = c + dc;
            if (nc < 0 || nc > 7) continue;
            final to = oneR * 8 + nc;
            final target = b[to];
            if ((target.isNotEmpty && isWhitePiece(target) != white) || to == ep) {
              if (oneR == promoRow) {
                for (final pr in ['q', 'r', 'b', 'n']) add(to, pr);
              } else {
                add(to);
              }
            }
          }
        }
      } else if (type == 'N' || type == 'K') {
        final offsets = type == 'N'
            ? const [[-2, -1], [-2, 1], [-1, -2], [-1, 2], [1, -2], [1, 2], [2, -1], [2, 1]]
            : const [[-1, -1], [-1, 0], [-1, 1], [0, -1], [0, 1], [1, -1], [1, 0], [1, 1]];
        for (final d in offsets) {
          final nr = r + d[0], nc = c + d[1];
          if (nr >= 0 && nr < 8 && nc >= 0 && nc < 8 && freeOrEnemy(nr * 8 + nc)) {
            add(nr * 8 + nc);
          }
        }
        if (type == 'K') {
          // Castling
          if (white && sq == 60) {
            if (castle.contains('K') && b[61].isEmpty && b[62].isEmpty &&
                b[63] == 'R' && !attacked(60, false) && !attacked(61, false) &&
                !attacked(62, false)) add(62);
            if (castle.contains('Q') && b[59].isEmpty && b[58].isEmpty &&
                b[57].isEmpty && b[56] == 'R' && !attacked(60, false) &&
                !attacked(59, false) && !attacked(58, false)) add(58);
          }
          if (!white && sq == 4) {
            if (castle.contains('k') && b[5].isEmpty && b[6].isEmpty &&
                b[7] == 'r' && !attacked(4, true) && !attacked(5, true) &&
                !attacked(6, true)) add(6);
            if (castle.contains('q') && b[3].isEmpty && b[2].isEmpty &&
                b[1].isEmpty && b[0] == 'r' && !attacked(4, true) &&
                !attacked(3, true) && !attacked(2, true)) add(2);
          }
        }
      } else {
        final dirs = <List<int>>[];
        if (type == 'B' || type == 'Q') {
          dirs.addAll(const [[-1, -1], [-1, 1], [1, -1], [1, 1]]);
        }
        if (type == 'R' || type == 'Q') {
          dirs.addAll(const [[-1, 0], [1, 0], [0, -1], [0, 1]]);
        }
        for (final d in dirs) {
          int nr = r + d[0], nc = c + d[1];
          while (nr >= 0 && nr < 8 && nc >= 0 && nc < 8) {
            final to = nr * 8 + nc;
            if (b[to].isEmpty) {
              add(to);
            } else {
              if (isWhitePiece(b[to]) != white) add(to);
              break;
            }
            nr += d[0];
            nc += d[1];
          }
        }
      }
    }
    return moves;
  }

  List<Move> legalMoves() {
    return pseudoMoves().where((m) {
      final next = apply(m);
      return !next.inCheck(white);
    }).toList();
  }

  Position apply(Move m) {
    final pos = copy();
    final piece = pos.b[m.from];
    final captured = pos.b[m.to];
    final type = piece.toUpperCase();
    final isEpCapture = type == 'P' && m.to == ep && captured.isEmpty &&
        colOf(m.from) != colOf(m.to);
    pos.b[m.from] = '';
    if (isEpCapture) {
      pos.b[m.to + (white ? 8 : -8)] = '';
    }
    if (type == 'P' && m.promo.isNotEmpty) {
      pos.b[m.to] = white ? m.promo.toUpperCase() : m.promo;
    } else {
      pos.b[m.to] = piece;
    }
    // Castling rook move
    if (type == 'K' && (m.to - m.from).abs() == 2) {
      if (m.to == 62) { pos.b[61] = pos.b[63]; pos.b[63] = ''; }
      if (m.to == 58) { pos.b[59] = pos.b[56]; pos.b[56] = ''; }
      if (m.to == 6) { pos.b[5] = pos.b[7]; pos.b[7] = ''; }
      if (m.to == 2) { pos.b[3] = pos.b[0]; pos.b[0] = ''; }
    }
    // Update castling rights
    if (piece == 'K') { pos.castle.remove('K'); pos.castle.remove('Q'); }
    if (piece == 'k') { pos.castle.remove('k'); pos.castle.remove('q'); }
    if (m.from == 63 || m.to == 63) pos.castle.remove('K');
    if (m.from == 56 || m.to == 56) pos.castle.remove('Q');
    if (m.from == 7 || m.to == 7) pos.castle.remove('k');
    if (m.from == 0 || m.to == 0) pos.castle.remove('q');
    pos.ep = -1;
    if (type == 'P' && (m.to - m.from).abs() == 16) {
      pos.ep = (m.from + m.to) ~/ 2;
    }
    pos.half = (type == 'P' || captured.isNotEmpty || isEpCapture) ? 0 : half + 1;
    if (!white) pos.full = full + 1;
    pos.white = !white;
    return pos;
  }

  Move? moveFromUci(String uci) {
    if (uci.length < 4) return null;
    final from = parseSq(uci.substring(0, 2));
    final to = parseSq(uci.substring(2, 4));
    final promo = uci.length > 4 ? uci[4] : '';
    for (final m in legalMoves()) {
      if (m.from == from && m.to == to &&
          (m.promo == promo || (promo.isEmpty && m.promo == 'q'))) {
        return m;
      }
    }
    return null;
  }

  String san(Move m) {
    final piece = b[m.from];
    final type = piece.toUpperCase();
    String s;
    if (type == 'K' && (m.to - m.from).abs() == 2) {
      s = colOf(m.to) == 6 ? 'O-O' : 'O-O-O';
    } else if (type == 'P') {
      final isCapture = b[m.to].isNotEmpty || m.to == ep;
      s = isCapture
          ? '${'abcdefgh'[colOf(m.from)]}x${sqName(m.to)}'
          : sqName(m.to);
      if (m.promo.isNotEmpty) s += '=${m.promo.toUpperCase()}';
    } else {
      final others = legalMoves().where((o) =>
          o.to == m.to && o.from != m.from && b[o.from] == piece).toList();
      var dis = '';
      if (others.isNotEmpty) {
        final sameFile = others.any((o) => colOf(o.from) == colOf(m.from));
        dis = sameFile ? '${8 - rowOf(m.from)}' : 'abcdefgh'[colOf(m.from)];
      }
      s = '$type$dis${b[m.to].isNotEmpty ? 'x' : ''}${sqName(m.to)}';
    }
    final next = apply(m);
    if (next.inCheck(next.white)) {
      s += next.legalMoves().isEmpty ? '#' : '+';
    }
    return s;
  }

  // Material + simple positional score, from White's point of view (centipawns).
  int evaluate() {
    const values = {'P': 100, 'N': 320, 'B': 330, 'R': 500, 'Q': 900, 'K': 0};
    int score = 0;
    for (int sq = 0; sq < 64; sq++) {
      final p = b[sq];
      if (p.isEmpty) continue;
      final w = isWhitePiece(p);
      final type = p.toUpperCase();
      int v = values[type] ?? 0;
      final r = rowOf(sq), c = colOf(sq);
      if (type == 'P') v += (w ? (6 - r) : (r - 1)) * 7;
      if (type == 'N' || type == 'B') {
        v += (7 - ((c - 3).abs() + (r - 3).abs())) * 4;
      }
      if (type == 'R') v += (w ? (7 - r) : r) * 2;
      score += w ? v : -v;
    }
    return score;
  }

  int _search(int depth, int alpha, int beta) {
    if (depth == 0) return (white ? 1 : -1) * evaluate();
    final moves = legalMoves();
    if (moves.isEmpty) {
      return inCheck(white) ? -100000 - depth : 0;
    }
    if (half >= 100) return 0;
    moves.sort((a, b2) => _captureValue(b2).compareTo(_captureValue(a)));
    int best = -1000000;
    for (final m in moves) {
      final score = -apply(m)._search(depth - 1, -beta, -alpha);
      if (score > best) best = score;
      if (best > alpha) alpha = best;
      if (alpha >= beta) break;
    }
    return best;
  }

  int _captureValue(Move m) {
    const values = {'P': 100, 'N': 320, 'B': 330, 'R': 500, 'Q': 900, 'K': 0};
    final t = b[m.to];
    if (t.isEmpty) return m.promo == 'q' ? 900 : 0;
    return values[t.toUpperCase()] ?? 0;
  }

  // Built-in fallback engine (used only if Stockfish fails to start).
  Move? bestMoveBuiltin(int depth, {bool blunder = false}) {
    final moves = legalMoves();
    if (moves.isEmpty) return null;
    final scored = <MapEntry<Move, int>>[];
    for (final m in moves) {
      final score = depth <= 1
          ? apply(m).evaluate() * (white ? 1 : -1)
          : -apply(m)._search(depth - 1, -1000000, 1000000);
      scored.add(MapEntry(m, score));
    }
    scored.sort((a, b2) => b2.value.compareTo(a.value));
    if (blunder && scored.length > 3 && Random().nextInt(100) < 45) {
      final pool = scored.take(4).toList();
      return pool[Random().nextInt(pool.length)].key;
    }
    return scored.first.key;
  }
}
