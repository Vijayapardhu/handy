import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:handy/data/aus_portal.dart';

/// The AUS portal publishes two table shapes; the parser must read both or a
/// student sees "no subjects" for half a semester.
void main() {
  group('AusSnapshot.fromHtml', () {
    test('reads the header-labelled tblReport shape', () {
      const html = '''
      <div id='divProfile_Present'>
      <table id="tblReport">
        <tr><th>Subject</th><th>Total Held</th><th>Total Attended</th><th>%</th></tr>
        <tr><td>Data Structures</td><td>42</td><td>38</td><td>90.5</td></tr>
        <tr><td>Python Lab</td><td>20</td><td>14</td><td>70.0</td></tr>
        <tr><td>Total</td><td>62</td><td>52</td><td>83.9</td></tr>
      </table></div>''';

      final snapshot = AusSnapshot.fromHtml(html);

      expect(snapshot.subjects, hasLength(2));
      expect(snapshot.subjects[0].name, 'Data Structures');
      expect(snapshot.subjects[0].held, 42);
      expect(snapshot.subjects[0].attended, 38);
      expect(snapshot.subjects[0].percentage, closeTo(90.5, 0.01));
      expect(snapshot.subjects[1].name, 'Python Lab');
      // The Total row is the portal's own sum, never a subject.
      expect(snapshot.totalHeld, 62);
      expect(snapshot.totalAttended, 52);
    });

    test('reads the bare positional shape with no header', () {
      const html = '''
      <table>
        <tr><td>1.</td><td>Operating Systems</td><td>30</td><td>25</td><td>83.33</td></tr>
        <tr><td>2.</td><td>Software Engineering</td><td>28</td><td>27</td><td>96.43</td></tr>
      </table>''';

      final snapshot = AusSnapshot.fromHtml(html);

      expect(snapshot.subjects, hasLength(2));
      expect(snapshot.subjects[0].name, 'Operating Systems');
      expect(snapshot.subjects[0].held, 30);
      expect(snapshot.subjects[0].attended, 25);
      // Percentage recomputed when the cell carries one already.
      expect(snapshot.subjects[0].percentage, closeTo(83.33, 0.01));
      expect(snapshot.subjects[1].attended, 27);
    });

    test('computes a missing percentage from held and attended', () {
      const html = '''
      <table>
        <tr><td>DBMS</td><td>40</td><td>10</td></tr>
      </table>''';

      final snapshot = AusSnapshot.fromHtml(html);

      expect(snapshot.subjects.single.held, 40);
      expect(snapshot.subjects.single.attended, 10);
      expect(snapshot.subjects.single.percentage, closeTo(25.0, 0.01));
    });

    test('extracts the student name from the bio-data block', () {
      // Real portal HTML wraps bio-data inside #divProfile_BioData with
      // label / ":" / value triples.
      const html = '''
      <div id="divProfile_BioData">
        <table>
          <tr><td>Admission.No</td><td>:</td><td>A001</td></tr>
          <tr><td>RollNo</td><td>:</td><td>26B21CS058</td></tr>
          <tr><td>Name</td><td>:</td><td>Vijayaa Pardhu</td></tr>
          <tr><td>Course</td><td>:</td><td>B.Tech</td></tr>
          <tr><td>Branch</td><td>:</td><td>Computer Science</td></tr>
          <tr><td>Semester</td><td>:</td><td>IV</td></tr>
          <tr><td>Gender</td><td>:</td><td>Male</td></tr>
          <tr><td>DOB</td><td>:</td><td>01/01/2005</td></tr>
          <tr><td>Mobile.No</td><td>:</td><td>9876543210</td></tr>
          <tr><td>Email</td><td>:</td><td>test@aec.edu.in</td></tr>
        </table>
        <img src="https://portal.example.com/photo.jpg" />
      </div>
      <table id="tblReport">
        <tr><th>Subject</th><th>Total Held</th><th>Total Attended</th><th>%</th></tr>
        <tr><td>Data Structures</td><td>42</td><td>38</td><td>90.5</td></tr>
      </table>''';

      final snapshot = AusSnapshot.fromHtml(html);

      expect(snapshot.studentName, 'Vijayaa Pardhu');
      expect(snapshot.rollNumber, '26B21CS058');
      expect(snapshot.admissionNo, 'A001');
      expect(snapshot.course, 'B.Tech');
      expect(snapshot.branch, 'Computer Science');
      expect(snapshot.semesterLabel, 'IV');
      expect(snapshot.gender, 'Male');
      expect(snapshot.dob, '01/01/2005');
      expect(snapshot.mobileNo, '9876543210');
      expect(snapshot.email, 'test@aec.edu.in');
      expect(snapshot.photoUrl, 'https://portal.example.com/photo.jpg');
      expect(snapshot.subjects, hasLength(1));
      expect(snapshot.subjects[0].name, 'Data Structures');
    });

    test('skips rows that hold no numbers at all', () {
      const html = '<table><tr><td>Holiday</td><td>-</td><td>-</td></tr></table>';

      expect(AusSnapshot.fromHtml(html).subjects, isEmpty);
    });
  });

  group('AusTimetable.fromResponse', () {
    test('parses a full timetable response', () {
      final response = jsonEncode({
        'd': jsonEncode({
          'timetables': [
            {'ttno': 6, 'ttname': 'T6(CA3)'},
          ],
          'subjects': [
            {
              'subjectid': 2188,
              'subjectcode': '2501AI06',
              'subjectname': 'DATA ANALYTICS ENGINE',
              'short_name': 'DAE',
            },
            {
              'subjectid': 2191,
              'subjectcode': '2501CS02',
              'subjectname': 'OPERATING SYSTEMS',
              'short_name': 'OS',
            },
          ],
          'faculty': [
            {
              'subjectid': 2188,
              'facultyid': 484,
              'employeecode': '3202',
              'employeename': 'Dr. RAMESH KUMAR',
              'noof_students': 72,
              'opted_students': 71,
              'roomno': 'RB-221',
              'blockname': 'Ramanujan Bhavan',
            },
          ],
          'ttdetails': [
            {
              'dayid': 1,
              'periodno': 1,
              'fromtime': '09:30:00',
              'totime': '10:20:00',
              'subjectid': 2188,
              'subject_type': 'T',
            },
            {
              'dayid': 1,
              'periodno': 2,
              'fromtime': '10:20:00',
              'totime': '11:10:00',
              'subjectid': 2191,
              'subject_type': 'T',
            },
          ],
          'periods': [],
        }),
      });

      final tt = AusTimetable.fromResponse(response);

      expect(tt.ttNo, 6);
      expect(tt.ttName, 'T6(CA3)');
      expect(tt.subjects, hasLength(2));
      expect(tt.slots, hasLength(2));

      // First subject has faculty info
      final first = tt.subjects.firstWhere((s) => s.code == '2501AI06');
      expect(first.name, 'DATA ANALYTICS ENGINE');
      expect(first.shortName, 'DAE');
      expect(first.facultyId, '3202');
      expect(first.facultyName, 'Dr. RAMESH KUMAR');
      expect(first.room, 'RB-221');
      expect(first.block, 'Ramanujan Bhavan');
      expect(first.strength, 72);
      expect(first.opted, 71);

      // Slot parsing
      final slot0 = tt.slots[0];
      expect(slot0.dayOfWeek, 1); // Mon % 7 = 1
      expect(slot0.periodNo, 1);
      expect(slot0.startTime, '09:30');
      expect(slot0.endTime, '10:20');
      expect(slot0.subjectCode, '2501AI06');
      expect(slot0.type, 'lecture');

      final slot1 = tt.slots[1];
      expect(slot1.type, 'lecture');
    });

    test('returns empty timetable on malformed JSON', () {
      final tt = AusTimetable.fromResponse('not json at all');
      expect(tt.ttNo, 1);
      expect(tt.slots, isEmpty);
      expect(tt.subjects, isEmpty);
    });

    test('returns empty when inner d is not a string', () {
      final response = jsonEncode({'d': 42});
      final tt = AusTimetable.fromResponse(response);
      expect(tt.slots, isEmpty);
    });

    test('handles missing ttdetails gracefully', () {
      final response = jsonEncode({
        'd': jsonEncode({
          'timetables': [],
          'subjects': [],
          'ttdetails': [],
        }),
      });
      final tt = AusTimetable.fromResponse(response);
      expect(tt.ttNo, 1);
      expect(tt.slots, isEmpty);
    });

    test('maps subject_type codes correctly', () {
      final response = jsonEncode({
        'd': jsonEncode({
          'timetables': [{'ttno': 1, 'ttname': 'T1'}],
          'subjects': [
            {'subjectid': 1, 'subjectcode': 'CS101', 'subjectname': 'Intro'},
          ],
          'faculty': [],
          'ttdetails': [
            {'dayid': 1, 'periodno': 1, 'fromtime': '09:00', 'totime': '10:00', 'subjectid': 1, 'subject_type': 'L'},
            {'dayid': 1, 'periodno': 2, 'fromtime': '10:00', 'totime': '11:00', 'subjectid': 1, 'subject_type': 'O'},
            {'dayid': 1, 'periodno': 3, 'fromtime': '11:00', 'totime': '12:00', 'subjectid': 1, 'subject_type': 'X'},
          ],
        }),
      });
      final tt = AusTimetable.fromResponse(response);
      expect(tt.slots[0].type, 'lab');
      expect(tt.slots[1].type, 'technical');
      expect(tt.slots[2].type, 'activity');
    });
  });
}
