import 'package:sqflite/sqflite.dart';

import '../database.dart';
import '../models.dart';
import 'privacy_models.dart';

/// Privacy/Status tables + queries (DB v8), as an extension so
/// database.dart stays the single schema owner but this feature's
/// SQL lives with the feature. All on-device only.
Future<void> createPrivacyTables(Database db) async {
  await db.execute('''CREATE TABLE IF NOT EXISTS blocked_people(
    block_key TEXT PRIMARY KEY, pubkey TEXT NOT NULL DEFAULT '',
    device_id TEXT, name TEXT NOT NULL DEFAULT '', username TEXT,
    blocked_at INTEGER NOT NULL DEFAULT 0)''');
  await db.execute('''CREATE TABLE IF NOT EXISTS reports(
    id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, target_pubkey TEXT,
    target_name TEXT NOT NULL DEFAULT '', message_id TEXT,
    snippet TEXT NOT NULL DEFAULT '', reason TEXT NOT NULL,
    details TEXT NOT NULL DEFAULT '', created_at INTEGER NOT NULL DEFAULT 0,
    incoming INTEGER NOT NULL DEFAULT 0)''');
  await db.execute('''CREATE TABLE IF NOT EXISTS message_receipts(
    chat_id TEXT NOT NULL, message_id TEXT NOT NULL,
    by_id TEXT NOT NULL, kind TEXT NOT NULL,
    ts INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(message_id, by_id, kind))''');
  await db.execute('''CREATE TABLE IF NOT EXISTS status_updates(
    id TEXT PRIMARY KEY, author_pubkey TEXT NOT NULL DEFAULT '',
    author_id TEXT NOT NULL DEFAULT '',
    author_name TEXT NOT NULL DEFAULT '', kind TEXT NOT NULL DEFAULT 'text',
    body TEXT NOT NULL DEFAULT '', bg_color INTEGER NOT NULL DEFAULT 0,
    theme INTEGER NOT NULL DEFAULT 0,
    media_path TEXT, media_data TEXT, media_url TEXT,
    media_key TEXT, media_iv TEXT, media_tag TEXT, media_hash TEXT,
    duration_ms INTEGER NOT NULL DEFAULT 0,
    created_at INTEGER NOT NULL DEFAULT 0,
    expires_at INTEGER NOT NULL DEFAULT 0,
    mine INTEGER NOT NULL DEFAULT 0, viewed_at INTEGER,
    audience_json TEXT, room_id TEXT NOT NULL DEFAULT '')''');
  await db.execute(
    'CREATE INDEX IF NOT EXISTS idx_status_author '
    'ON status_updates(author_pubkey, created_at)',
  );
  await db.execute('''CREATE TABLE IF NOT EXISTS status_views(
    status_id TEXT NOT NULL, viewer_pubkey TEXT NOT NULL,
    viewer_name TEXT NOT NULL DEFAULT '',
    viewed_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(status_id, viewer_pubkey))''');
}

extension AppDatabasePrivacy on AppDatabase {
  Database get _db => raw;

  // ---- locked chats ----
  Future<void> setChatLocked(String chatId, bool locked) => _db.update(
    'chats',
    {'locked_chat': locked ? 1 : 0},
    where: 'id = ?',
    whereArgs: [chatId],
  );

  // ---- blocked people ----
  Future<List<BlockedPerson>> blockedPeople() async {
    final rows = await _db.query('blocked_people', orderBy: 'blocked_at DESC');
    return rows.map(BlockedPerson.fromMap).toList();
  }

  Future<bool> isBlocked({String? pubkey, String? deviceId}) async {
    if ((pubkey == null || pubkey.isEmpty) &&
        (deviceId == null || deviceId.isEmpty)) {
      return false;
    }
    final rows = await _db.query(
      'blocked_people',
      columns: ['block_key'],
      where:
          '(pubkey != \'\' AND pubkey = ?) OR '
          '(device_id IS NOT NULL AND device_id != \'\' AND device_id = ?)',
      whereArgs: [pubkey ?? '', deviceId ?? ''],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<void> blockPerson(BlockedPerson person) async {
    await _db.insert(
      'blocked_people',
      person.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    // Mirror onto the DM row so gates/notifications are one read.
    if (person.pubkey.isNotEmpty) {
      await _db.update(
        'chats',
        {'blocked': 1, 'unread': 0},
        where: 'peer_pubkey = ?',
        whereArgs: [person.pubkey],
      );
    }
  }

  Future<void> unblockPerson(BlockedPerson person) async {
    await _db.delete(
      'blocked_people',
      where: 'block_key = ?',
      whereArgs: [person.key],
    );
    if (person.pubkey.isNotEmpty) {
      await _db.update(
        'chats',
        {'blocked': 0},
        where: 'peer_pubkey = ?',
        whereArgs: [person.pubkey],
      );
    }
  }

  // ---- reports ----
  Future<void> saveReport(ReportRecord report) => _db.insert(
    'reports',
    report.toMap(),
    conflictAlgorithm: ConflictAlgorithm.replace,
  );

  Future<List<ReportRecord>> reports({bool incomingOnly = false}) async {
    final rows = await _db.query(
      'reports',
      where: incomingOnly ? 'incoming = 1' : null,
      orderBy: 'created_at DESC',
      limit: 200,
    );
    return rows.map(ReportRecord.fromMap).toList();
  }

  // ---- receipts ----
  /// Record a delivered/read receipt for one of MY messages.
  /// Returns true when it advanced the message's tick state.
  Future<bool> applyReceipt({
    required String chatId,
    required String messageId,
    required String byId,
    required String kind, // delivered | read
    required int ts,
  }) async {
    final msg = await messageById(messageId);
    if (msg == null || !msg.mine || msg.deleted) return false;
    await _db.insert('message_receipts', {
      'chat_id': chatId,
      'message_id': messageId,
      'by_id': byId,
      'kind': kind,
      'ts': ts,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    final column = kind == 'read' ? 'read_at' : 'delivered_at';
    final current = kind == 'read' ? msg.readAt : msg.deliveredAt;
    if (current != null && current >= ts) return false;
    await _db.update(
      'messages',
      {
        column: ts,
        // A read receipt implies delivered.
        if (kind == 'read' && msg.deliveredAt == null) 'delivered_at': ts,
      },
      where: 'id = ?',
      whereArgs: [messageId],
    );
    return true;
  }

  Future<List<({String byId, String kind, int ts})>> receiptsFor(
    String messageId,
  ) async {
    final rows = await _db.query(
      'message_receipts',
      where: 'message_id = ?',
      whereArgs: [messageId],
      orderBy: 'ts ASC',
    );
    return rows
        .map(
          (r) => (
            byId: r['by_id']! as String,
            kind: r['kind']! as String,
            ts: (r['ts'] as int?) ?? 0,
          ),
        )
        .toList();
  }

  /// Inbound messages in a chat the sender has not yet had a read
  /// receipt for (newest [limit]) — sent when the chat opens.
  Future<List<Message>> unreadInbound(String chatId, {int limit = 50}) async {
    final rows = await _db.query(
      'messages',
      where: 'chat_id = ? AND mine = 0 AND locked = 0 AND deleted = 0',
      whereArgs: [chatId],
      orderBy: 'created_at DESC',
      limit: limit,
    );
    return rows.map(Message.fromMap).toList();
  }

  // ---- view once ----
  /// Scrub a view-once copy on this phone: content + media refs
  /// gone, placeholder row kept. Returns the media file path so
  /// the caller can delete the file.
  Future<String?> scrubViewOnce(
    String messageId, {
    bool markOpened = true,
  }) async {
    final msg = await messageById(messageId);
    if (msg == null) return null;
    await _db.update(
      'messages',
      {
        'body': '',
        'media_path': null,
        'media_name': null,
        'media_type': null,
        'media_size': 0,
        'media_url': null,
        'media_data': null,
        'media_key': null,
        'media_iv': null,
        'media_tag': null,
        'media_hash': null,
        'view_once_opened': markOpened ? 1 : 0,
      },
      where: 'id = ?',
      whereArgs: [messageId],
    );
    return msg.mediaPath;
  }

  Future<void> markViewOnceOpened(String messageId) => _db.update(
    'messages',
    {'view_once_opened': 1},
    where: 'id = ?',
    whereArgs: [messageId],
  );

  // ---- status ----
  Future<void> saveStatus(StatusUpdate status) => _db.insert(
    'status_updates',
    status.toMap(),
    conflictAlgorithm: ConflictAlgorithm.ignore,
  );

  Future<StatusUpdate?> statusById(String id) async {
    final rows = await _db.query(
      'status_updates',
      where: 'id = ?',
      whereArgs: [id],
    );
    return rows.isEmpty ? null : StatusUpdate.fromMap(rows.first);
  }

  /// Unexpired updates, newest first. Expired rows are swept by
  /// [deleteExpiredStatus]; filtering here too means a missed
  /// sweep never shows a stale story.
  Future<List<StatusUpdate>> activeStatus({int? nowMs}) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final rows = await _db.query(
      'status_updates',
      where: 'expires_at > ?',
      whereArgs: [now],
      orderBy: 'created_at DESC',
      limit: 500,
    );
    return rows.map(StatusUpdate.fromMap).toList();
  }

  Future<void> markStatusViewed(String id, int atMs) => _db.update(
    'status_updates',
    {'viewed_at': atMs},
    where: 'id = ? AND viewed_at IS NULL',
    whereArgs: [id],
  );

  Future<void> updateStatusMedia(StatusUpdate status) => _db.update(
    'status_updates',
    {
      'media_path': status.mediaPath,
      'media_data': status.mediaData,
      'media_url': status.mediaUrl,
      'media_key': status.mediaKey,
      'media_iv': status.mediaIv,
      'media_tag': status.mediaTag,
      'media_hash': status.mediaHash,
    },
    where: 'id = ?',
    whereArgs: [status.id],
  );

  Future<void> deleteStatus(String id) async {
    await _db.transaction((txn) async {
      await txn.delete('status_updates', where: 'id = ?', whereArgs: [id]);
      await txn.delete('status_views', where: 'status_id = ?', whereArgs: [id]);
    });
  }

  /// Expiry cleanup: delete updates past 24h + their view rows.
  /// Returns on-device media paths for the caller to delete.
  Future<List<String>> deleteExpiredStatus({int? nowMs}) async {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final paths = <String>[];
    await _db.transaction((txn) async {
      final rows = await txn.query(
        'status_updates',
        columns: ['id', 'media_path'],
        where: 'expires_at <= ?',
        whereArgs: [now],
      );
      for (final row in rows) {
        final path = row['media_path'];
        if (path is String && path.isNotEmpty) paths.add(path);
        await txn.delete(
          'status_views',
          where: 'status_id = ?',
          whereArgs: [row['id']],
        );
      }
      await txn.delete(
        'status_updates',
        where: 'expires_at <= ?',
        whereArgs: [now],
      );
    });
    return paths;
  }

  Future<void> recordStatusView(StatusView view) => _db.insert('status_views', {
    'status_id': view.statusId,
    'viewer_pubkey': view.viewerPubkey,
    'viewer_name': view.viewerName,
    'viewed_at': view.viewedAt,
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<List<StatusView>> statusViews(String statusId) async {
    final rows = await _db.query(
      'status_views',
      where: 'status_id = ?',
      whereArgs: [statusId],
      orderBy: 'viewed_at DESC',
    );
    return rows
        .map(
          (r) => StatusView(
            statusId: r['status_id']! as String,
            viewerPubkey: r['viewer_pubkey']! as String,
            viewerName: (r['viewer_name'] as String?) ?? '',
            viewedAt: (r['viewed_at'] as int?) ?? 0,
          ),
        )
        .toList();
  }

  Future<int> pendingOutboxFor(String chatId) async {
    final rows = await _db.rawQuery(
      'SELECT COUNT(*) AS n FROM outbox WHERE chat_id = ?',
      [chatId],
    );
    return (rows.first['n'] as int?) ?? 0;
  }

  // ---- search tabs (messages / media / links / docs) ----
  // Locked chats are excluded: their content must not surface in
  // search while the folder is locked. View-once bodies too.
  static const _searchBase =
      'm.deleted = 0 AND m.locked = 0 AND c.locked_chat = 0';

  Future<List<({Message message, String chatTitle})>> searchMessages(
    String query, {
    String? chatId,
    int limit = 100,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final rows = await _db.rawQuery(
      'SELECT m.*, c.title AS _chat_title FROM messages m '
      'JOIN chats c ON c.id = m.chat_id WHERE $_searchBase '
      'AND m.view_once = 0 AND m.body LIKE ? '
      '${chatId != null ? 'AND m.chat_id = ? ' : ''}'
      'ORDER BY m.created_at DESC LIMIT ?',
      ['%$q%', ?chatId, limit],
    );
    return rows
        .map(
          (r) => (
            message: Message.fromMap(r),
            chatTitle: (r['_chat_title'] as String?) ?? '',
          ),
        )
        .toList();
  }

  /// [kind]: media (photo/video/audio) | docs (everything else
  /// with a file). Optional name/caption filter.
  Future<List<({Message message, String chatTitle})>> searchFiles(
    String kind, {
    String query = '',
    String? chatId,
    int limit = 200,
  }) async {
    final mediaClause = kind == 'media'
        ? "(m.media_type LIKE 'image/%' OR m.media_type LIKE 'video/%' "
              "OR m.media_type LIKE 'audio/%')"
        : "(m.media_type IS NULL OR (m.media_type NOT LIKE 'image/%' "
              "AND m.media_type NOT LIKE 'video/%' "
              "AND m.media_type NOT LIKE 'audio/%'))";
    final rows = await _db.rawQuery(
      'SELECT m.*, c.title AS _chat_title FROM messages m '
      'JOIN chats c ON c.id = m.chat_id WHERE $_searchBase '
      'AND m.media_name IS NOT NULL AND m.view_once = 0 '
      'AND $mediaClause '
      '${query.trim().isNotEmpty ? 'AND (m.media_name LIKE ? OR m.body LIKE ?) ' : ''}'
      '${chatId != null ? 'AND m.chat_id = ? ' : ''}'
      'ORDER BY m.created_at DESC LIMIT ?',
      [
        if (query.trim().isNotEmpty) ...[
          '%${query.trim()}%',
          '%${query.trim()}%',
        ],
        ?chatId,
        limit,
      ],
    );
    return rows
        .map(
          (r) => (
            message: Message.fromMap(r),
            chatTitle: (r['_chat_title'] as String?) ?? '',
          ),
        )
        .toList();
  }

  Future<List<({Message message, String chatTitle, List<String> links})>>
  searchLinks({String query = '', String? chatId, int limit = 200}) async {
    final rows = await _db.rawQuery(
      'SELECT m.*, c.title AS _chat_title FROM messages m '
      'JOIN chats c ON c.id = m.chat_id WHERE $_searchBase '
      'AND m.view_once = 0 AND (m.body LIKE ? OR m.body LIKE ?) '
      '${chatId != null ? 'AND m.chat_id = ? ' : ''}'
      'ORDER BY m.created_at DESC LIMIT ?',
      ['%http://%', '%https://%', ?chatId, limit],
    );
    final urlRe = RegExp(r'https?://[^\s<>"\)\]]+');
    final q = query.trim().toLowerCase();
    return rows
        .map((r) {
          final message = Message.fromMap(r);
          return (
            message: message,
            chatTitle: (r['_chat_title'] as String?) ?? '',
            links: urlRe
                .allMatches(message.body)
                .map((m) => m.group(0)!)
                .toList(),
          );
        })
        .where(
          (e) =>
              e.links.isNotEmpty &&
              (q.isEmpty ||
                  e.links.any((l) => l.toLowerCase().contains(q)) ||
                  e.message.body.toLowerCase().contains(q)),
        )
        .toList();
  }
}
