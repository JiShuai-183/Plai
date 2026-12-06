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
              AiMessageBubble(role: ChatRole.user, content: '用户消息'),
              AiMessageBubble(role: ChatRole.assistant, content: 'AI 回复'),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(SelectableText), findsNWidgets(2));
    expect(find.byType(SelectionArea), findsNWidgets(2));
    expect(find.byIcon(Icons.copy), findsNothing);
    expect(find.byTooltip('复制'), findsNothing);
  });

  testWidgets('点击消息气泡外部空白时 TapRegion 收到 outside 回调', (
    WidgetTester tester,
  ) async {
    var outsideTaps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              Positioned(
                left: 20,
                top: 20,
                child: TapRegion(
                  onTapOutside: (_) => outsideTaps++,
                  child: const AiMessageBubble(
                    role: ChatRole.assistant,
                    content: '这是一段可以被用户选择的 AI 对话内容。',
                  ),
                ),
              ),
              const Positioned(left: 20, top: 180, child: Text('消息列表空白处')),
            ],
          ),
        ),
      ),
    );

    await tester.tapAt(const Offset(350, 350));
    await tester.pumpAndSettle();
    expect(outsideTaps, 1);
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
              AiMessageBubble(role: ChatRole.tool, content: '{"ok":true}'),
            ],
          ),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('ai_message_body')), findsNWidgets(2));
    expect(find.byType(SelectionArea), findsNWidgets(2));
    expect(find.byIcon(Icons.copy), findsNothing);
    expect(find.byTooltip('复制'), findsNothing);
  });
}
