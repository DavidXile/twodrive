import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:twodrive_dav/main.dart';
import 'package:twodrive_dav/workspace_navigation.dart';

import 'overview_test.dart' show OverviewClient;

class _CountedEntry extends MapView<String, dynamic> {
  _CountedEntry(String name) : super({'name': name, 'path': '/$name'});

  int nameReads = 0;

  @override
  dynamic operator [](Object? key) {
    if (key == 'name') nameReads++;
    return super[key];
  }
}

void main() {
  testWidgets(
    'directory redraws only inspect visible rows for an unchanged filter',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final listing = List.generate(
        10000,
        (i) => _CountedEntry(i == 9999 ? 'Needle.txt' : 'File-$i.txt'),
      );
      int reads() =>
          listing.fold<int>(0, (total, row) => total + row.nameReads);
      final client = OverviewClient()..entries = listing;
      addTearDown(client.dispose);
      await tester.pumpWidget(DavApp(client: client));
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('navigation')),
          matching: find.text(WorkspacePage.files.label),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('File-0.txt'), findsOneWidget);
      final initial = reads();
      await tester.enterText(find.byType(TextField), 'neEdLe');
      await tester.pump();
      expect(find.text('Needle.txt'), findsOneWidget);
      final filtered = reads();
      for (var i = 0; i < 5; i++) {
        await client.refreshStatus();
        await tester.pump();
      }
      final redraws = reads() - filtered;
      expect(initial, lessThan(200));
      expect(redraws, lessThan(50));

      final beforeExtension = reads();
      await tester.enterText(find.byType(TextField), 'needle.T');
      await tester.pump();
      expect(find.text('Needle.txt'), findsOneWidget);
      expect(reads() - beforeExtension, lessThan(10));
      await tester.enterText(find.byType(TextField), 'needle');
      await tester.pump();

      // A new snapshot must invalidate the filter even at the same path and size.
      client.entries = [...listing.take(9999), _CountedEntry('New-needle.pdf')];
      await client.refreshStatus();
      await tester.pump();
      expect(find.text('Needle.txt'), findsNothing);
      expect(find.text('New-needle.pdf'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'file-3.tx');
      await tester.pump();
      expect(find.text('File-3.txt'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '');
      await tester.pump();
      expect(find.text('File-0.txt'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'not-in-directory');
      await tester.pump();
      expect(find.text('没有匹配的文件'), findsOneWidget);
      client.profiles.first['revision'] = 'new-revision';
      await client.refreshStatus();
      await tester.pump();
      expect(find.text('File-0.txt'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
