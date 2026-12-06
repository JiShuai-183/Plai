import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plai/data/models/chat_message.dart';
import 'package:plai/features/ai/ai_message_bubble.dart';

void main() {
  testWidgets('用户与 AI 消息均提供可选择的正文，不提供一键复制', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              AiMessageBubble(
                role: ChatRole.user,
                content: '你好，Plai 👋\n第二行内容',
              ),
              AiMessageBubble(role: ChatRole.assistant, content: 'AI 的回复正文'),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(SelectableText), findsNWidgets(2));
    expect(find.byTooltip('复制消息'), findsNothing);
    expect(find.byIcon(Icons.copy), findsNothing);
  });

  testWidgets('点击消息气泡外部空白取消正文选择', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SizedBox.expand(
            child: AiMessageBubble(
              role: ChatRole.assistant,
              content: '这是一段可以被用户选择的 AI 对话内容。',
            ),
          ),
        ),
      ),
    );

    final textFinder = find.byKey(const ValueKey('ai_message_body'));
    final selectionAreaFinder = find.byType(SelectionArea);
    final selectionArea = tester.state<SelectionAreaState>(selectionAreaFinder);
    await tester.longPress(textFinder);
    await tester.pumpAndSettle();

    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    expect(find.byType(SelectionArea), findsOneWidget);
    expect(selectionArea.selectableRegion.selectionOverlay, isNull);
  });

  testWidgets('流式消息正文仍可选择，空消息和工具消息不渲染复制按钮', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              AiMessageBubble(
                role: ChatRole.assistant,
                content: '正在生成',
                streaming: true,
              ),
              AiMessageBubble(role: ChatRole.assistant, content: ''),
              AiMessageBubble(role: ChatRole.tool, content: '内部记录'),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(SelectableText), findsNWidgets(2));
    expect(find.byTooltip('复制消息'), findsNothing);
  });
}
