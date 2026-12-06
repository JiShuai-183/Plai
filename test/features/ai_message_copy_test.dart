import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plai/data/models/chat_message.dart';
import 'package:plai/features/ai/ai_message_bubble.dart';

void main() {
  testWidgets('用户消息可选择正文，整条复制保留原始多行文本', (WidgetTester tester) async {
    const content = '你好，Plai 👋\n第二行保留  ';
    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText =
              (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AiMessageBubble(role: ChatRole.user, content: content),
        ),
      ),
    );

    expect(find.byType(SelectableText), findsOneWidget);
    expect(find.byTooltip('复制消息'), findsOneWidget);
    await tester.tap(find.byTooltip('复制消息'));
    await tester.pump();

    expect(copiedText, content);
    expect(find.text('已复制'), findsOneWidget);
  });

  testWidgets('流式回复不提供整条复制按钮，内容仍可选择', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: AiMessageBubble(
            role: ChatRole.assistant,
            content: '正在生成',
            streaming: true,
          ),
        ),
      ),
    );

    expect(find.byType(SelectableText), findsOneWidget);
    expect(find.byTooltip('复制消息'), findsNothing);
  });

  testWidgets('空消息与工具消息不显示整条复制按钮', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              AiMessageBubble(role: ChatRole.assistant, content: ''),
              AiMessageBubble(role: ChatRole.tool, content: '内部记录'),
            ],
          ),
        ),
      ),
    );

    expect(find.byTooltip('复制消息'), findsNothing);
  });
}
