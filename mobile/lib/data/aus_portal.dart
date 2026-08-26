import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:encrypt/encrypt.dart' as encrypt;
import 'package:flutter_inappwebview/flutter_inappwebview.dart' hide Cookie;

/// Signs a student in to the Aditya University (AUS) portal and reads their
/// attendance — on the phone, with no Handy server in between.
///
/// Every other campus goes through /api/verify, which logs in server-side and
/// mints a Firebase custom token. AUS cannot work that way: its portal sits
/// behind a domain-locked Cloudflare Turnstile that only passes inside a real
/// browser engine. So the check happens here, in a headless WebView:
///
///   1. Load default.aspx and wait for the form.
///   2. Wait out the Turnstile if one is on the page — it usually solves
///      itself without any interaction; the poll is just how long we are
///      willing to wait for that.
///   3. Fill the encrypted password the same way the portal's own JS does
///      (AES-CBC, key = IV = a fixed portal secret) and click login.
///   4. When StudentMaster.aspx lands, lift ASP.NET_SessionId + frmAuth out
///      of the cookie store.
///
/// From there plain HttpClient calls carry those cookies, exactly as the
/// desktop extension does against AEC.
class AusPortal {
  AusPortal();

  static const _host = 'info.aec.edu.in';
  static const _prefix = '/aus';
  static const _loginPath = '$_prefix/default.aspx';
  static const _studentMasterPath = '$_prefix/StudentMaster.aspx';

  /// The portal encrypts the password in the page before posting it. Key and
  /// IV are the same fixed string served to every browser, so this is not a
  /// secret of ours — it is the portal's own obfuscation, replayed so our
  /// submission is byte-identical to a human's.
  static const _aesSecret = '8701661282118308';

  static const _timeout = Duration(seconds: 20);

  /// Starts as a plausible Android UA and is replaced by whatever the WebView
  /// itself reports after login, because Cloudflare scores consistency: the
  /// TLS handshake belongs to the system WebView, so later requests should
  /// claim the same agent it used.
  String _userAgent =
      'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/123.0.0.0 Mobile Safari/537.36';

  final Map<String, String> _cookies = {};

  /// Proves the credentials, then returns attendance + timetable.
  Future<AusSnapshot> signInAndFetch({
    required String rollNumber,
    required String password,
  }) async {
    try {
      final cookies = await _loginViaWebView(
        rollNumber.trim().toUpperCase(),
        await _encryptPassword(password),
      );
      _cookies.addAll(cookies);

      final sessionId = _cookies['ASP.NET_SessionId'];
      final frmAuth = _cookies['frmAuth'];
      if (sessionId == null || sessionId.isEmpty || frmAuth == null || frmAuth.isEmpty) {
        throw const AusAuthException('invalid_credentials', _invalidCredentialsMessage);
      }
    } on AusAuthException {
      rethrow;
    } on SocketException {
      throw const AusAuthException('network', _networkMessage);
    } catch (_) {
      throw const AusAuthException('portal_failed', _portalFailedMessage);
    }

    // StudentMaster establishes which academic menu this session may see; the
    // extension walks the same page before asking for the profile.
    await _sendRequest('GET', _studentMasterPath, followRedirects: true);

    final attendance = await _fetchAttendance();
    final timetable = await fetchTimetable(rollNumber.trim().toUpperCase())
        .catchError((_) => null);

    return AusSnapshot(
      studentName: attendance.studentName,
      rollNumber: attendance.rollNumber,
      admissionNo: attendance.admissionNo,
      course: attendance.course,
      branch: attendance.branch,
      semesterLabel: attendance.semesterLabel,
      photoUrl: attendance.photoUrl,
      gender: attendance.gender,
      dob: attendance.dob,
      mobileNo: attendance.mobileNo,
      email: attendance.email,
      subjects: attendance.subjects,
      timetable: timetable,
    );
  }

  Future<String> _encryptPassword(String password) async {
    final key = encrypt.Key.fromUtf8(_aesSecret);
    final iv = encrypt.IV.fromUtf8(_aesSecret);
    final aes = encrypt.Encrypter(
      encrypt.AES(key, mode: encrypt.AESMode.cbc, padding: 'PKCS7'),
    );
    return aes.encrypt(password, iv: iv).base64;
  }

  /// The whole identity check, inside a headless WebView.
  ///
  /// Resolves with the portal's cookies or completes with an error; the
  /// timeout is the backstop for a challenge that never resolves, because a
  /// spinner that never ends is worse than an honest failure.
  Future<Map<String, String>> _loginViaWebView(
    String rollNumber,
    String encryptedPassword,
  ) async {
    final completer = Completer<Map<String, String>>();

    HeadlessInAppWebView? webview;
    Timer? timeoutTimer;

    void cleanup() {
      timeoutTimer?.cancel();
      try {
        webview?.dispose();
      } catch (_) {
        // Disposing twice, or after the engine tore itself down, is not an
        // error worth surfacing over the login result.
      }
    }

    timeoutTimer = Timer(const Duration(seconds: 45), () {
      cleanup();
      if (!completer.isCompleted) {
        completer.completeError(const AusAuthException('portal_failed', _portalFailedMessage));
      }
    });

    webview = HeadlessInAppWebView(
      initialSize: const Size(360, 800),
      initialUrlRequest: URLRequest(url: WebUri('https://$_host$_loginPath')),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        domStorageEnabled: true,
        databaseEnabled: true,
        thirdPartyCookiesEnabled: true,
        javaScriptCanOpenWindowsAutomatically: true,
      ),
      onLoadStop: (controller, url) async {
        if (completer.isCompleted) return;
        final currentUrl = url?.toString() ?? '';

        if (currentUrl.contains('default.aspx')) {
          await _attemptLogin(controller, completer, rollNumber, encryptedPassword);
        } else if (currentUrl.contains('StudentMaster.aspx')) {
          await _extractSession(controller, currentUrl, completer, cleanup);
        }
      },
    );

    try {
      await webview.run();
    } catch (e) {
      cleanup();
      if (!completer.isCompleted) completer.completeError(e);
    }
    return completer.future;
  }

  /// Waits for the form, waits out Turnstile, fills the fields and clicks.
  ///
  /// Everything here polls rather than trusts one snapshot: the portal renders
  /// progressively and the challenge mounts late, so a single check taken at
  /// onLoadStop would see neither.
  Future<void> _attemptLogin(
    InAppWebViewController controller,
    Completer<Map<String, String>> completer,
    String rollNumber,
    String encryptedPassword,
  ) async {
    var formReady = false;
    for (var i = 0; i < 20; i++) {
      if (completer.isCompleted) return;
      final ready = await controller.evaluateJavascript(
        source: "document.querySelector('#txtUserId') !== null",
      );
      if (ready == true) {
        formReady = true;
        break;
      }
      await Future.delayed(const Duration(milliseconds: 300));
    }
    if (!formReady || completer.isCompleted) return;

    // Turnstile solves itself inside a real engine; all we do is give it time
    // and refuse to submit without a token when the widget is present — a
    // token-less submit fails at the server anyway.
    final hasTurnstile = await controller.evaluateJavascript(source: '''
      document.querySelector('.cf-turnstile') !== null ||
      document.querySelector('[name="cf-turnstile-response"]') !== null ||
      document.querySelector('iframe[src*="cloudflare"]') !== null
    ''');
    if (hasTurnstile == true) {
      for (var i = 0; i < 30; i++) {
        if (completer.isCompleted) return;
        final token = await controller.evaluateJavascript(
          source:
              "var el = document.querySelector('[name=\"cf-turnstile-response\"]'); el ? el.value : '';",
        );
        if (token != null && token.toString().isNotEmpty) break;
        await Future.delayed(const Duration(milliseconds: 500));
      }
    }
    if (completer.isCompleted) return;

    final jsCode = """
      (function() {
        var user = document.querySelector('#txtUserId') ||
                   document.querySelector('[id*="txtUserId"]');
        var pass = document.querySelector('#txtPassword') ||
                   document.querySelector('[id*="txtPassword"]');
        var hidden = document.querySelector('#hdnpwd') ||
                     document.querySelector('[id*="hdnpwd"]');
        var studentRadio = document.querySelector('#rbtStudent') ||
                           document.querySelector('[id*="rbtStudent"]');

        if (user) user.value = '$rollNumber';
        if (pass) pass.value = '$encryptedPassword';
        if (hidden) hidden.value = '$encryptedPassword';
        if (studentRadio) studentRadio.checked = true;

        var btn = document.querySelector('#btnLogin') ||
                  document.querySelector('[id*="btnLogin"]') ||
                  document.querySelector('#imgBtn2');
        if (btn) { btn.click(); }
        else if (typeof __doPostBack === 'function') { __doPostBack('btnLogin', ''); }
        else { var f = document.querySelector('form'); if (f) f.submit(); }
      })();
    """;

    try {
      await controller.evaluateJavascript(source: jsCode);
    } catch (_) {
      // A failed injection leaves us to the 45s backstop, which reports the
      // failure once instead of racing it here.
    }
  }

  Future<void> _extractSession(
    InAppWebViewController controller,
    String currentUrl,
    Completer<Map<String, String>> completer,
    void Function() cleanup,
  ) async {
    try {
      final ua = await controller.evaluateJavascript(source: 'navigator.userAgent');
      if (ua != null && ua.toString().isNotEmpty) _userAgent = ua.toString();

      final cookiesList = await CookieManager.instance().getCookies(url: WebUri(currentUrl));
      final extracted = <String, String>{
        for (final c in cookiesList) c.name: c.value.toString(),
      };

      final sessionId = extracted['ASP.NET_SessionId'];
      final frmAuth = extracted['frmAuth'];
      if (sessionId == null || sessionId.isEmpty || frmAuth == null || frmAuth.isEmpty) {
        completer.completeError(
          const AusAuthException('invalid_credentials', _invalidCredentialsMessage),
        );
      } else {
        completer.complete(extracted);
      }
    } catch (e) {
      completer.completeError(e);
    } finally {
      cleanup();
    }
  }

  /// Reads the attendance table out of ShowStudentProfileNew — the same JSON-
  /// wrapped HTML fragment the extension parses, reached with the session
  /// cookies the WebView just earned.
  Future<AusSnapshot> _fetchAttendance() async {
    final profilePath = '$_prefix/Academics/StudentProfile.aspx?scrid=17';
    final profilePage = await _sendRequest('GET', profilePath, followRedirects: true);

    final rollNoMatch = RegExp(
      r'id="ctl00_CapPlaceHolder_txtRollNo"[^>]*value="([^"]+)"',
    ).firstMatch(profilePage.body);
    final rollNo = rollNoMatch?.group(1) ?? '';

    final authToken = _cookies['AuthToken'] ?? _cookies['authtoken'] ?? '';
    final showResp = await _sendRequest(
      'POST',
      '$_prefix/Academics/studentprofile.aspx/ShowStudentProfileNew',
      followRedirects: false,
      contentType: 'application/json; charset=UTF-8',
      body: jsonEncode({'RollNo': rollNo, 'isImageDisplay': false}),
      extraHeaders: {
        'Origin': 'https://$_host',
        HttpHeaders.refererHeader: 'https://$_host$profilePath',
        'X-Requested-With': 'XMLHttpRequest',
        'X-Auth-Token': authToken,
        'Accept': 'application/json, text/javascript, */*',
      },
    );

    if (showResp.statusCode == HttpStatus.unauthorized) {
      throw const AusAuthException('invalid_credentials', _invalidCredentialsMessage);
    }
    if (showResp.statusCode != HttpStatus.ok) {
      throw const AusAuthException('portal_failed', _portalFailedMessage);
    }

    String html;
    try {
      html = (jsonDecode(showResp.body) as Map<String, dynamic>)['d'] as String? ?? '';
    } catch (_) {
      html = showResp.body;
    }
    if (html.isEmpty) {
      throw const AusAuthException('portal_failed', _emptyResponseMessage);
    }
    return AusSnapshot.fromHtml(html);
  }

  /// Fetches the timetable from ShowTimeTables — the same AJAX endpoint the
  /// extension's autoTimetable.js triggers.  Returns null when the portal has
  /// no timetable published yet for this session.
  Future<AusTimetable?> fetchTimetable(String rollNo) async {
    final timetablePagePath =
        '$_prefix/Academics/studenttimetableoption.aspx';
    // Walk the page so ASP.NET viewstate/validation tokens are populated.
    await _sendRequest('GET', timetablePagePath, followRedirects: true);

    final authToken = _cookies['AuthToken'] ?? _cookies['authtoken'] ?? '';
    final resp = await _sendRequest(
      'POST',
      '$_prefix/Academics/studenttimetableoption.aspx/ShowTimeTables',
      followRedirects: false,
      contentType: 'application/json; charset=UTF-8',
      body: jsonEncode({'RollNo': rollNo}),
      extraHeaders: {
        'Origin': 'https://$_host',
        HttpHeaders.refererHeader: 'https://$_host$timetablePagePath',
        'X-Requested-With': 'XMLHttpRequest',
        'X-Auth-Token': authToken,
        'Accept': 'application/json, text/javascript, */*',
      },
    );
    if (resp.statusCode != HttpStatus.ok) return null;

    return AusTimetable.fromResponse(resp.body);
  }

  Future<_PortalResponse> _sendRequest(
    String method,
    String path, {
    required bool followRedirects,
    String? body,
    String? contentType,
    Map<String, String>? extraHeaders,
  }) async {
    final client = HttpClient()..connectionTimeout = _timeout;
    try {
      var uri = Uri.parse('https://$_host$path');
      var currentMethod = method;
      var redirects = 0;

      while (true) {
        final request = currentMethod.toUpperCase() == 'POST'
            ? await client.postUrl(uri)
            : await client.getUrl(uri);
        request.followRedirects = false;
        request.headers.set(HttpHeaders.userAgentHeader, _userAgent);
        request.headers.set(HttpHeaders.cookieHeader, _cookieHeader);
        if (contentType != null) request.headers.set(HttpHeaders.contentTypeHeader, contentType);
        extraHeaders?.forEach(request.headers.set);
        if (body != null) {
          final bytes = utf8.encode(body);
          request.contentLength = bytes.length;
          request.add(bytes);
        }

        final response = await request.close().timeout(_timeout);
        final responseBody = await response.fold<List<int>>(
          <int>[],
          (buffer, data) => buffer..addAll(data),
        ).then((bytes) => utf8.decode(bytes, allowMalformed: true));

        for (final cookie in response.cookies) {
          _cookies[cookie.name] = cookie.value;
        }

        final location = response.headers.value(HttpHeaders.locationHeader);
        final isRedirect = response.statusCode == HttpStatus.movedPermanently ||
            response.statusCode == HttpStatus.found ||
            response.statusCode == HttpStatus.seeOther ||
            response.statusCode == HttpStatus.temporaryRedirect;
        if (!followRedirects || !isRedirect || location == null || location.isEmpty) {
          return _PortalResponse(response.statusCode, responseBody);
        }
        if (++redirects > 8) {
          throw Exception('Portal redirected too many times');
        }
        uri = uri.resolve(location);
        currentMethod = 'GET';
      }
    } finally {
      client.close(force: true);
    }
  }

  String get _cookieHeader =>
      _cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

  static const _invalidCredentialsMessage =
      'That roll number and portal password did not work. This is your college portal password.';
  static const _networkMessage = 'Could not reach the college portal. Check your connection.';
  static const _portalFailedMessage =
      'The college portal did not finish signing you in. Try again in a minute.';
  static const _emptyResponseMessage =
      'Signed in, but the college portal sent nothing back. Try again in a minute.';
}

class AusAuthException implements Exception {
  const AusAuthException(this.code, this.message);
  final String code;
  final String message;

  @override
  String toString() => message;
}

class _PortalResponse {
  const _PortalResponse(this.statusCode, this.body);
  final int statusCode;
  final String body;
}

/// One subject's row from the profile attendance table.
class AusSubjectAttendance {
  const AusSubjectAttendance({
    required this.name,
    required this.held,
    required this.attended,
    required this.percentage,
  });

  /// The portal prints a display name, not a code — AUS has no short codes in
  /// this table, so the name is also what becomes the subject id slug.
  final String name;
  final int held;
  final int attended;
  final double percentage;
}

/// One slot from the portal's timetable response (ttdetails row).
class AusTimetableSlot {
  const AusTimetableSlot({
    required this.dayOfWeek,
    required this.periodNo,
    required this.startTime,
    required this.endTime,
    required this.subjectCode,
    required this.type,
  });

  /// 0 = Sunday .. 6 = Saturday, matching DateTime.weekday % 7.
  final int dayOfWeek;
  final int periodNo;
  final String startTime; // "HH:mm"
  final String endTime;
  final String subjectCode;
  /// "lecture" | "lab" | "technical" | "activity"
  final String type;
}

/// Parsed timetable from the portal's ShowTimeTables AJAX response.
class AusTimetable {
  const AusTimetable({
    required this.ttNo,
    required this.ttName,
    required this.subjects,
    required this.slots,
  });

  final int ttNo;
  final String ttName;
  final List<AusTimetableSubject> subjects;
  final List<AusTimetableSlot> slots;

  /// subject_type -> the app's type string.
  static const _subjectType = {'T': 'lecture', 'L': 'lab', 'O': 'technical'};

  /// "09:30:00" -> "09:30"
  static String _toHm(dynamic value) {
    final text = (value ?? '').toString().trim();
    final match = RegExp(r'^(\d{2}:\d{2})').firstMatch(text);
    return match != null ? match.group(1)! : '';
  }

  /// Parses the JSON response from ShowTimeTables.  The portal wraps its
  /// payload in an ASP.NET `{"d": "..."}` envelope; the inner string is itself
  /// JSON containing `timetables`, `subjects`, `faculty`, `ttdetails`, and
  /// `periods` arrays.
  factory AusTimetable.fromResponse(String body) {
    // Outer envelope: {"d": "{\"timetables\":[...],...}"}
    Map<String, dynamic> envelope;
    try {
      envelope = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      return const AusTimetable(ttNo: 1, ttName: '', subjects: [], slots: []);
    }
    final inner = envelope['d'];
    if (inner is! String || inner.isEmpty) {
      return const AusTimetable(ttNo: 1, ttName: '', subjects: [], slots: []);
    }

    Map<String, dynamic> data;
    try {
      data = jsonDecode(inner) as Map<String, dynamic>;
    } catch (_) {
      return const AusTimetable(ttNo: 1, ttName: '', subjects: [], slots: []);
    }

    // --- Timetables header ---------------------------------------------------
    final ttList = data['timetables'];
    final tt = (ttList is List && ttList.isNotEmpty)
        ? ttList.first as Map<String, dynamic>
        : <String, dynamic>{};
    final ttNo = (tt['ttno'] as num?)?.toInt() ?? 1;
    final ttName = _cleanText(tt['ttname'] ?? '');

    // --- Faculty, keyed by portal subjectid ----------------------------------
    final facultyBySubjectId = <int, Map<String, dynamic>>{};
    final rawFaculty = data['faculty'];
    if (rawFaculty is List) {
      for (final row in rawFaculty) {
        if (row is Map<String, dynamic>) {
          final id = (row['subjectid'] as num?)?.toInt();
          if (id != null) facultyBySubjectId[id] = row;
        }
      }
    }

    // --- Subjects ------------------------------------------------------------
    final subjectsById = <int, AusTimetableSubject>{};
    final subjects = <AusTimetableSubject>[];
    final rawSubjects = data['subjects'];
    if (rawSubjects is List) {
      for (final row in rawSubjects) {
        if (row is! Map<String, dynamic>) continue;
        final id = (row['subjectid'] as num?)?.toInt();
        final code = _cleanText(row['subjectcode'] ?? '');
        if (id == null || code.isEmpty) continue;
        final faculty = facultyBySubjectId[id];
        final subject = AusTimetableSubject(
          portalSubjectId: id,
          code: code,
          name: _cleanText(row['subjectname'] ?? ''),
          shortName: _cleanText(row['short_name'] ?? ''),
          facultyId: _cleanText(faculty?['employeecode'] ?? ''),
          facultyName: _cleanText(faculty?['employeename'] ?? ''),
          room: faculty?['roomno'] != null
              ? _cleanText(faculty!['roomno'])
              : null,
          block: faculty?['blockname'] != null
              ? _cleanText(faculty!['blockname'])
              : null,
          strength: (faculty?['noof_students'] as num?)?.toInt(),
          opted: (faculty?['opted_students'] as num?)?.toInt(),
        );
        subjectsById[id] = subject;
        subjects.add(subject);
      }
    }

    // --- Slots (ttdetails) ---------------------------------------------------
    final slots = <AusTimetableSlot>[];
    final rawDetails = data['ttdetails'];
    if (rawDetails is List) {
      for (final row in rawDetails) {
        if (row is! Map<String, dynamic>) continue;
        final subjectId = (row['subjectid'] as num?)?.toInt();
        final subject = subjectId != null ? subjectsById[subjectId] : null;
        final start = _toHm(row['fromtime']);
        final end = _toHm(row['totime']);
        if (subject == null || start.isEmpty || end.isEmpty) continue;
        final rawType = (row['subject_type'] ?? '').toString().toUpperCase();
        slots.add(AusTimetableSlot(
          dayOfWeek: ((row['dayid'] as num?)?.toInt() ?? 1) % 7,
          periodNo: (row['periodno'] as num?)?.toInt() ?? 0,
          startTime: start,
          endTime: end,
          subjectCode: subject.code,
          type: _subjectType[rawType] ?? 'activity',
        ));
      }
    }

    return AusTimetable(ttNo: ttNo, ttName: ttName, subjects: subjects, slots: slots);
  }
}

/// One subject row from the timetable response, carrying faculty and room.
class AusTimetableSubject {
  const AusTimetableSubject({
    required this.portalSubjectId,
    required this.code,
    required this.name,
    required this.shortName,
    required this.facultyId,
    required this.facultyName,
    required this.room,
    required this.block,
    required this.strength,
    required this.opted,
  });

  final int portalSubjectId;
  final String code;
  final String name;
  final String shortName;
  final String facultyId;
  final String facultyName;
  final String? room;
  final String? block;
  final int? strength;
  final int? opted;
}

String _cleanText(String input) => input
    .replaceAll(RegExp(r'<[^>]+>'), ' ')
    .replaceAll('&nbsp;', ' ')
    .replaceAll('&amp;', '&')
    .replaceAll('&quot;', '"')
    .replaceAll('&#39;', "'")
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// What the portal said about one student, parsed.
class AusSnapshot {
  const AusSnapshot({
    required this.studentName,
    required this.rollNumber,
    required this.admissionNo,
    required this.course,
    required this.branch,
    required this.semesterLabel,
    required this.photoUrl,
    required this.gender,
    required this.dob,
    required this.mobileNo,
    required this.email,
    required this.subjects,
    required this.timetable,
  });

  final String studentName;
  final String rollNumber;
  final String admissionNo;
  final String course;
  final String branch;
  final String semesterLabel;
  final String? photoUrl;
  final String gender;
  final String dob;
  final String mobileNo;
  final String email;
  final List<AusSubjectAttendance> subjects;
  final AusTimetable? timetable;

  int get totalHeld => subjects.fold(0, (sum, s) => sum + s.held);
  int get totalAttended => subjects.fold(0, (sum, s) => sum + s.attended);

  /// Parses the HTML fragment the AJAX endpoint wraps in its `d` field.
  ///
  /// Two shapes exist in the wild: a `tblReport` table whose header names its
  /// columns, and a bare table where the numbers simply follow the subject.
  /// The header path wins when a header exists; otherwise cells are matched
  /// positionally, taking the first two integers after the subject text as
  /// held then attended.
  factory AusSnapshot.fromHtml(String html) {
    final bio = _parseBioData(html);

    var tableHtml = html;
    final reportMatch = RegExp(
      r'<table[^>]*id=["'']tblReport["''][^>]*>(.*?)</table>',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(html);
    if (reportMatch != null) tableHtml = reportMatch.group(1) ?? html;

    final rowMatches = RegExp(
      r'<tr[^>]*>(.*?)</tr>',
      caseSensitive: false,
      dotAll: true,
    ).allMatches(tableHtml);

    int? nameIdx;
    int? heldIdx;
    int? attendedIdx;
    int? percentIdx;

    final subjects = <AusSubjectAttendance>[];

    for (final row in rowMatches) {
      final rowHtml = row.group(1) ?? '';
      final cells = RegExp(
        r'<t[dh][^>]*>(.*?)</t[dh]>',
        caseSensitive: false,
        dotAll: true,
      )
          .allMatches(rowHtml)
          .map((c) => _cleanText(c.group(1) ?? ''))
          .toList();

      if (RegExp(r'<th\b', caseSensitive: false).hasMatch(rowHtml)) {
        for (var i = 0; i < cells.length; i++) {
          final lower = cells[i].toLowerCase().trim();
          if (lower.contains('subject') || lower.contains('course') || lower.contains('paper')) {
            nameIdx = i;
          } else if (lower.contains('held')) {
            heldIdx = i;
          } else if (lower.contains('attend') && !lower.contains('attendance')) {
            attendedIdx = i;
          } else if (lower == '%' || lower.contains('percent')) {
            percentIdx = i;
          }
        }
        continue;
      }

      if (cells.where((c) => c.isNotEmpty).length < 3) continue;

      String? name;
      int? held;
      int? attended;
      double? percentage;

      if (nameIdx != null && heldIdx != null && attendedIdx != null) {
        if (nameIdx < cells.length && cells[nameIdx].isNotEmpty) name = cells[nameIdx];
        if (heldIdx < cells.length) held = int.tryParse(cells[heldIdx]);
        if (attendedIdx < cells.length) attended = int.tryParse(cells[attendedIdx]);
        if (percentIdx != null && percentIdx < cells.length) {
          percentage = _parsePercent(cells[percentIdx]);
        }
      } else {
        for (var i = 0; i < cells.length; i++) {
          final cell = cells[i];
          if (cell.isEmpty) continue;
          final lower = cell.toLowerCase();
          if (lower == 'total') break;
          final looksLikeSubject = RegExp(r'[a-z]').hasMatch(lower) &&
              !lower.contains('percentage') &&
              !lower.contains('attended') &&
              !lower.contains('held');
          if (looksLikeSubject) {
            name = cell;
            final numbers = [
              for (var j = i + 1; j < cells.length; j++)
                if (int.tryParse(cells[j]) != null) int.parse(cells[j]),
            ];
            if (numbers.length >= 2) {
              held = numbers[0];
              attended = numbers[1];
            }
            break;
          }
        }
      }

      percentage ??= _scanForPercent(cells);
      if (percentage == null && held != null && held > 0 && attended != null) {
        percentage = attended / held * 100;
      }

      if (name == null || held == null || attended == null) continue;
      final lowerName = name.toLowerCase();
      if (lowerName == 'total' ||
          lowerName.contains('subject') ||
          RegExp(r'^s\.?\s*(no|l)\.?$').hasMatch(lowerName)) {
        continue;
      }

      subjects.add(AusSubjectAttendance(
        name: name,
        held: held,
        attended: attended,
        percentage: percentage ?? 0.0,
      ));
    }

    return AusSnapshot(
      studentName: bio['studentName'] ?? '',
      rollNumber: bio['rollNumber'] ?? '',
      admissionNo: bio['admissionNo'] ?? '',
      course: bio['course'] ?? '',
      branch: bio['branch'] ?? '',
      semesterLabel: bio['semesterLabel'] ?? '',
      photoUrl: bio['photoUrl'],
      gender: bio['gender'] ?? '',
      dob: bio['dob'] ?? '',
      mobileNo: bio['mobileNo'] ?? '',
      email: bio['email'] ?? '',
      subjects: subjects,
      timetable: null,
    );
  }

  /// Parses the "Personal Details" table from the profile HTML, extracting
  /// bio-data fields matching the extension's BIO_FIELD_MAP.
  static Map<String, String?> _parseBioData(String html) {
    final bio = <String, String?>{};

    // The personal details table lives inside #divProfile_BioData
    final bioDivMatch = RegExp(
      r'<div[^>]*id="divProfile_BioData"[^>]*>(.*?)</div>',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(html);

    if (bioDivMatch != null) {
      final bioHtml = bioDivMatch.group(1) ?? '';
      // Find the first table in the bio-data div (personal details)
      final tableMatch = RegExp(
        r'<table[^>]*>(.*?)</table>',
        caseSensitive: false,
        dotAll: true,
      ).firstMatch(bioHtml);

      if (tableMatch != null) {
        final tableHtml = tableMatch.group(1) ?? '';
        final rows = RegExp(
          r'<tr[^>]*>(.*?)</tr>',
          caseSensitive: false,
          dotAll: true,
        ).allMatches(tableHtml);

        // Field mapping: portal label -> our key
        const fieldMap = {
          'admission.no': 'admissionNo',
          'rollno': 'rollNumber',
          'name': 'studentName',
          'course': 'course',
          'branch': 'branch',
          'semester': 'semesterLabel',
          'gender': 'gender',
          'dob': 'dob',
          'mobile.no': 'mobileNo',
          'email': 'email',
        };

        for (final row in rows) {
          final rowHtml = row.group(1) ?? '';
          final cells = RegExp(
            r'<td[^>]*>(.*?)</td>',
            caseSensitive: false,
            dotAll: true,
          )
              .allMatches(rowHtml)
              .map((c) => _cleanText(c.group(1) ?? ''))
              .toList();

          // Walk in triples: label, ":", value [, label, ":", value]
          for (var i = 0; i + 2 < cells.length; i++) {
            if (cells[i + 1] != ':') continue;
            final key = fieldMap[cells[i].toLowerCase().trim()];
            if (key != null && !bio.containsKey(key)) {
              bio[key] = cells[i + 2].isEmpty ? null : cells[i + 2];
            }
          }
        }
      }
    }

    // Photo: the <img> tag inside #divProfile_BioData
    final imgMatch = RegExp(
      r'<div[^>]*id="divProfile_BioData"[^>]*>.*?<img[^>]+src="([^"]+)"',
      caseSensitive: false,
      dotAll: true,
    ).firstMatch(html);
    bio['photoUrl'] = imgMatch?.group(1);

    return bio;
  }

  static double? _parsePercent(String raw) {
    final normalized = raw.trim().startsWith('.') ? '0${raw.trim()}' : raw.trim();
    final value = double.tryParse(normalized);
    return (value != null && value >= 0 && value <= 100) ? value : null;
  }

  /// Percentages sometimes land in no labelled column; the last plausible
  /// number in the row is then the only candidate left.
  ///
  /// Decimal-looking values only: an integer here is far more often an
  /// attended count than "100%", and reading it as one turned every row
  /// without a % column into a lie about its own attendance.
  static double? _scanForPercent(List<String> cells) {
    for (final cell in cells.reversed) {
      final trimmed = cell.replaceAll('%', '').trim();
      if (!trimmed.contains('.')) continue;
      final value = _parsePercent(trimmed);
      if (value != null) return value;
    }
    return null;
  }

}
