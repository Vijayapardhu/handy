import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'aus_portal.dart';
import 'repository.dart' show Repository;

// The portal's failure type is part of this class's contract — callers catch
// AusAuthException from signInAndSync either way.
export 'aus_portal.dart' show AusAuthException;

/// Turns a successful AUS portal sign-in into a Handy account with live
/// attendance — entirely from the phone.
///
/// AEC/ACET/AGBS get here through /api/verify, which proves the credentials
/// server-side and mints a custom token. AUS's Turnstile blocks any server,
/// so [AusPortal] does the proving inside a headless WebView and this class
/// does what the extension's import would have done afterwards:
///
///   1. Create (or reuse) the Firebase account — same synthetic
///      `roll@handy.local` email and default password the web uses.
///   2. Write the `students/{uid}` stub the security rules require at create
///      time (`profileComplete: false`), then update it to complete.
///   3. Write subjects + attendance summaries into the student's private
///      `self-<uid>` namespace, byte-compatible with buildImportDocs() in
///      src/services/students/collegePortalImportService.ts so the web app,
///      extension and this phone all produce identical documents.
///
/// ## Where the password lives
///
/// Same answer as PortalAuth: on the device only, encrypted by
/// flutter_secure_storage under the Android Keystore. It is kept so
/// attendance can re-sync itself; it is wiped on sign-out and when the
/// portal rejects it.
class AusSync {
  AusSync({
    FirebaseAuth? auth,
    FirebaseFirestore? db,
    FlutterSecureStorage? storage,
    AusPortal? portal,
  })  : _auth = auth ?? FirebaseAuth.instance,
        _db = db ?? FirebaseFirestore.instance,
        _storage = storage ?? const FlutterSecureStorage(),
        _portal = portal ?? AusPortal();

  final FirebaseAuth _auth;
  final FirebaseFirestore _db;
  final FlutterSecureStorage _storage;
  final AusPortal _portal;

  static const _rollKey = 'handy.aus.roll';
  static const _passwordKey = 'handy.aus.password';
  static const _lastSyncKey = 'handy.aus.lastSync';

  /// Same cadence as PortalAuth: half an hour between asks, plus one forced
  /// refresh once the teaching day has ended since the last sync.
  static const dayCompleteHour = 17;
  static const _minGap = Duration(minutes: 30);

  /// Proves the credentials against the college, then creates or opens the
  /// Handy account and imports everything. Throws [AusAuthException] for a
  /// rejected credential and [FirebaseAuthException] for an account problem.
  Future<void> signInAndSync({
    required String rollNumber,
    required String password,
    bool remember = true,
  }) async {
    final roll = rollNumber.trim().toUpperCase();

    // Identity first: nothing is written until the college has said yes.
    final snapshot = await _portal.signInAndFetch(rollNumber: roll, password: password);
    if (snapshot.subjects.isEmpty) {
      throw const AusAuthException(
        'empty_attendance',
        'Signed in, but the portal published no subjects yet. Try again after '
        'your timetable goes live.',
      );
    }

    final user = await _ensureFirebaseAccount(roll);

    await _import(user.uid, roll, snapshot);

    if (remember) {
      await _storage.write(key: _rollKey, value: roll);
      await _storage.write(key: _passwordKey, value: password);
      await _storage.write(key: _lastSyncKey, value: DateTime.now().toIso8601String());
    }
  }

  Future<bool> get hasSavedCredential async =>
      (await _storage.read(key: _passwordKey))?.isNotEmpty ?? false;

  /// The saved roll number, if any — used to pre-fill the sign-in screen.
  Future<String?> get savedRoll async => _storage.read(key: _rollKey);

  /// The saved portal password, if any — used to auto-login.
  Future<String?> get savedPassword async => _storage.read(key: _passwordKey);

  Future<bool> isResyncDue([DateTime? now]) async {
    if (!await hasSavedCredential) return false;

    final at = now ?? DateTime.now();
    final raw = await _storage.read(key: _lastSyncKey);
    final last = raw == null ? null : DateTime.tryParse(raw);
    if (last == null) return true;

    if (at.difference(last) >= _minGap) return true;

    final sameDay = last.year == at.year && last.month == at.month && last.day == at.day;
    return sameDay && last.hour < dayCompleteHour && at.hour >= dayCompleteHour;
  }

  /// Re-scrapes with the saved credential and re-imports. Silent by design —
  /// runs on app open; only a rejected password is worth acting on, and that
  /// clears the saved credential rather than looping.
  Future<bool> resync() async {
    final roll = await _storage.read(key: _rollKey);
    final password = await _storage.read(key: _passwordKey);
    if (roll == null || password == null) return false;

    try {
      final snapshot = await _portal.signInAndFetch(rollNumber: roll, password: password);
      final user = _auth.currentUser;
      if (user == null) return false;
      await _import(user.uid, roll, snapshot);
      await _storage.write(key: _lastSyncKey, value: DateTime.now().toIso8601String());
      return true;
    } on AusAuthException catch (error) {
      if (error.code == 'invalid_credentials') await forget();
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<bool> resyncIfDue() async => await isResyncDue() ? resync() : false;

  /// Drops the saved credential. Called on sign-out and on rejection.
  Future<void> forget() async {
    await _storage.delete(key: _rollKey);
    await _storage.delete(key: _passwordKey);
    await _storage.delete(key: _lastSyncKey);
  }

  /// Signs in with the shared Handy account scheme, creating the account on
  /// first success — the phone is now the place accounts are born for AUS,
  /// where previously there was no path at all.
  ///
  /// `invalid-credential` on an *existing* account means the student changed
  /// their Handy password on the web; recreating is impossible, so that error
  /// surfaces and the screen's "I set my own password" field handles it.
  Future<User> _ensureFirebaseAccount(String roll) async {
    final email = Repository.emailForRoll(roll);
    final password = Repository.defaultPassword;
    try {
      final cred = await _auth.signInWithEmailAndPassword(email: email, password: password);
      return cred.user!;
    } on FirebaseAuthException catch (e) {
      if (e.code != 'user-not-found' && e.code != 'invalid-credential') rethrow;
      try {
        final cred = await _auth.createUserWithEmailAndPassword(email: email, password: password);
        return cred.user!;
      } on FirebaseAuthException catch (c) {
        if (c.code == 'email-already-in-use') {
          // Lost the race against another device, or the password was changed
          // on the web. One more plain sign-in resolves the race case.
          final cred = await _auth.signInWithEmailAndPassword(email: email, password: password);
          return cred.user!;
        }
        rethrow;
      }
    }
  }

  /// The write half, mirroring buildImportDocs(): student update, subject set,
  /// summary set, stale subjects retired, timetable version + entries.
  /// One batch, all or nothing.
  Future<void> _import(String uid, String rollNumber, AusSnapshot snapshot) async {
    final now = DateTime.now().toIso8601String();
    final semesterId = 'self-$uid';

    await _ensureStudentStub(uid, rollNumber, now);

    final previouslyImported = await _db
        .collection('subjects')
        .where('semesterId', isEqualTo: semesterId)
        .where('active', isEqualTo: true)
        .get();

    // Archive any previously published timetable versions for this namespace.
    final oldVersions = await _db
        .collection('timetableVersions')
        .where('semesterId', isEqualTo: semesterId)
        .where('status', isEqualTo: 'published')
        .get();

    final batch = _db.batch();

    // --- Student profile update ------------------------------------------------
    // Derive year from semester label (e.g. "IV-B.Tech" -> 4)
    final year = _yearFromSemester(snapshot.semesterLabel);

    batch.update(_db.collection('students').doc(uid), {
      'name': snapshot.studentName,
      'department': snapshot.branch,
      'course': snapshot.course,
      'year': year,
      'section': snapshot.timetable?.ttName ?? '',
      'semesterId': semesterId,
      'collegeId': 'self-import',
      'photoUrl': snapshot.photoUrl,
      'admissionNo': snapshot.admissionNo,
      'semesterLabel': snapshot.semesterLabel,
      'gender': snapshot.gender,
      'dob': snapshot.dob,
      'mobileNo': snapshot.mobileNo,
      'profileComplete': true,
      'updatedAt': now,
    });

    // --- Subjects & attendance summaries ---------------------------------------
    final importedIds = <String>{};
    var index = 0;
    for (final subject in snapshot.subjects) {
      index += 1;
      final slug = _slugify(subject.name.isEmpty ? 'sl$index' : subject.name);
      final subjectId = 'self-$uid-$slug';
      importedIds.add(subjectId);

      // Match by name to the timetable subject for extra fields.
      // Uses normalized comparison and substring fallback for robust matching.
      final normalizedName = _normalizeName(subject.name);
      AusTimetableSubject? timetableSubject;
      for (final tt in (snapshot.timetable?.subjects ?? <AusTimetableSubject>[])) {
        final ttNormalized = _normalizeName(tt.name);
        if (ttNormalized == normalizedName ||
            ttNormalized.contains(normalizedName) ||
            normalizedName.contains(ttNormalized)) {
          timetableSubject = tt;
          break;
        }
      }

      batch.set(_db.collection('subjects').doc(subjectId), {
        'code': slug,
        'portalCode': timetableSubject?.code ?? '',
        'name': subject.name,
        'shortName': timetableSubject?.shortName ??
            (subject.name.length > 18
                ? '${subject.name.substring(0, 17)}…'
                : subject.name),
        'facultyId': timetableSubject?.facultyId ?? '',
        'facultyName': timetableSubject?.facultyName ?? '',
        'semesterId': semesterId,
        'department': snapshot.branch,
        'targetAttendance': null,
        'icon': 'book',
        'active': true,
        'createdAt': now,
        'updatedAt': now,
      });

      batch.set(_db.collection('attendanceSummaries').doc('${uid}_$subjectId'), {
        'studentId': uid,
        'subjectId': subjectId,
        'attended': subject.attended,
        'held': subject.held,
        'source': 'collegePortal',
        'updatedAt': now,
      });
    }

    // Retired, not deleted: rules grant no client delete here either.
    for (final doc in previouslyImported.docs) {
      if (!importedIds.contains(doc.id)) {
        batch.update(doc.reference, {'active': false, 'updatedAt': now});
      }
    }

    // --- Timetable -----------------------------------------------------------
    final timetable = snapshot.timetable;
    if (timetable != null && timetable.slots.isNotEmpty) {
      // Build a subject-code → self subject-id map so timetable entries can
      // reference the same subject docs the attendance side created.
      // Keys are lowercased attendance subject names; values are Firestore IDs.
      final subjectCodeToId = <String, String>{};
      // Also build a slug → id map for slug-based fallback matching.
      final slugToId = <String, String>{};
      for (final s in snapshot.subjects) {
        final slug = _slugify(s.name.isEmpty ? 'sl${snapshot.subjects.indexOf(s) + 1}' : s.name);
        final id = 'self-$uid-$slug';
        subjectCodeToId[_normalizeName(s.name)] = id;
        slugToId[slug] = id;
      }

      final versionId = 'self-$uid-tt${timetable.ttNo}';
      batch.set(_db.collection('timetableVersions').doc(versionId), {
        'semesterId': semesterId,
        'department': snapshot.branch,
        'section': timetable.ttName,
        'versionNumber': timetable.ttNo,
        'effectiveFrom': now.substring(0, 10),
        'effectiveUntil': null,
        'status': 'published',
        'publishedAt': now,
        'publishedBy': null,
        'createdAt': now,
      });

      for (final slot in timetable.slots) {
        // Match slot subject code to our imported subjects via timetable subjects.
        final matchedTimetableSubject = timetable.subjects
            .where((s) => s.code.toLowerCase() == slot.subjectCode.toLowerCase())
            .toList();
        final ttSubject = matchedTimetableSubject.isNotEmpty
            ? matchedTimetableSubject.first
            : null;
        // Find the corresponding imported subject ID by matching the name.
        // Tries: exact normalized match → slug match → substring/contains.
        String subjectId = '';
        if (ttSubject != null) {
          final normalizedName = _normalizeName(ttSubject.name);
          // 1) Exact normalized match.
          final byName = subjectCodeToId.entries
              .where((e) => e.key == normalizedName);
          if (byName.isNotEmpty) {
            subjectId = byName.first.value;
          } else {
            // 2) Slug-based match: slugify the timetable subject name and look up.
            final ttSlug = _slugify(ttSubject.name);
            if (slugToId.containsKey(ttSlug)) {
              subjectId = slugToId[ttSlug]!;
            } else {
              // 3) Substring / contains: the attendance name contains the timetable
              //    name or vice-versa (handles "Data Structures" vs "Data Structures
              //    and Applications").
              final contains = subjectCodeToId.entries.where((e) =>
                  e.key.contains(normalizedName) ||
                  normalizedName.contains(e.key));
              if (contains.isNotEmpty) subjectId = contains.first.value;
            }
          }
        }

        batch.set(_db.collection('timetableEntries').doc('$versionId-d${slot.dayOfWeek}-p${slot.periodNo}'), {
          'timetableVersionId': versionId,
          'dayOfWeek': slot.dayOfWeek,
          'startTime': slot.startTime,
          'endTime': slot.endTime,
          'subjectId': subjectId,
          'subjectName': ttSubject?.name ?? '',
          'subjectCode': ttSubject?.code ?? '',
          'facultyId': ttSubject?.facultyId ?? '',
          'facultyName': ttSubject?.facultyName ?? '',
          'room': ttSubject?.room,
          'block': ttSubject?.block,
          'periodNo': slot.periodNo,
          'strength': ttSubject?.strength,
          'opted': ttSubject?.opted,
          'type': slot.type,
          'active': true,
        });
      }

      // Archive old versions with a different ttNo.
      for (final doc in oldVersions.docs) {
        final oldTtNo = (doc.data()['versionNumber'] as num?)?.toInt();
        if (oldTtNo != null && oldTtNo != timetable.ttNo) {
          batch.update(doc.reference, {'status': 'archived', 'updatedAt': now});
        }
      }
    }

    await batch.commit();
  }

  /// The stub the rules insist on at create time. Idempotent: signup and sync
  /// are two steps, so a crash between them must not wedge the account.
  Future<void> _ensureStudentStub(String uid, String rollNumber, String now) async {
    final ref = _db.collection('students').doc(uid);
    final existing = await ref.get();
    if (existing.exists) return;
    await ref.set({
      'id': uid,
      'uid': uid,
      'rollNumber': rollNumber,
      'name': '',
      'email': Repository.emailForRoll(rollNumber),
      'department': '',
      'course': '',
      'year': 0,
      'section': '',
      'semesterId': '',
      'collegeId': '',
      'photoUrl': null,
      'profileComplete': false,
      'createdAt': now,
      'updatedAt': now,
    });
  }

  /// Matches slugify() in collegePortalImportService.ts, so the same subject
  /// lands on the same document id whichever client imported it.
  static String _slugify(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'(^-|-$)'), '');

  /// Normalizes a subject name for fuzzy matching: lowercase, collapse
  /// whitespace, strip common connectors and punctuation.
  static String _normalizeName(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[&+/\\,().]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  /// Derives year (1..4+) from a semester label like "IV-B.Tech" or "Sem 4".
  static int _yearFromSemester(String label) {
    if (label.isEmpty) return 0;
    final romanMap = {'i': 1, 'ii': 2, 'iii': 3, 'iv': 4, 'v': 5, 'vi': 6};
    final cleaned = label.toLowerCase().replaceAll(RegExp(r'[^a-z0-9\s]'), '');
    // Try roman numerals first: "IV B.Tech" or "iv- sem"
    for (final entry in romanMap.entries) {
      if (cleaned.contains(entry.key)) {
        // Semester 1-2 -> year 1, 3-4 -> year 2, 5-6 -> year 3, 7-8 -> year 4
        return ((entry.value - 1) ~/ 2) + 1;
      }
    }
    // Try digits: "Sem 4" or just "4"
    final digitMatch = RegExp(r'\d+').firstMatch(cleaned);
    if (digitMatch != null) {
      final sem = int.tryParse(digitMatch.group(0)!) ?? 0;
      if (sem > 0) return ((sem - 1) ~/ 2) + 1;
    }
    return 0;
  }
}
