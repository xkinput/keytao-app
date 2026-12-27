/// A text to practise.
typedef LearningSentence = ({String title, String text, String source});

const builtInSentences = <LearningSentence>[
  (title: '夜色与节奏', text: '夜色落下来时，桌前只剩下屏幕的光和键盘轻微的回声。', source: 'builtin'),
  (title: '呼吸与专注', text: '输入更像是在整理呼吸、整理节奏，也整理自己看待错误的方式。', source: 'builtin'),
  (title: '稳步重复', text: '看准字词，确认编码，按下去，再检查自己是不是在急躁里偷了步骤。', source: 'builtin'),
  (title: '没有迟疑', text: '眼睛知道自己在看什么，手指知道下一步应该去哪里。', source: 'builtin'),
  (title: '安静推进', text: '今天比昨天更稳一点，明天又比今天更完整一点。', source: 'builtin'),
  (title: '春风词组', text: '春风吹过山野，清晨的阳光照亮了远方的路途。', source: 'builtin'),
  (title: '高效沟通', text: '先理解编码规则，再通过高频词组建立自然的肌肉记忆。', source: 'builtin'),
  (title: '常用短句', text: '收到消息后会尽快处理，有新的进展我第一时间同步给你。', source: 'builtin'),
];

/// A word of a sentence with the codes that type it.
class LearningWord {
  const LearningWord({
    required this.text,
    required this.primaryCode,
    required this.codes,
    required this.isPhrase,
    required this.punctuation,
  });
  final String text, primaryCode;
  final List<String> codes;
  final bool isPhrase;

  /// Follows the word in the sentence. It is shown, not typed.
  final String punctuation;
}

/// The words to type in a plan from the core.
List<LearningWord> learningWords(Map<String, dynamic> plan) {
  final segments = (plan['segments'] as List? ?? const [])
      .whereType<Map>()
      .toList();
  final words = <LearningWord>[];
  for (var i = 0; i < segments.length; i++) {
    final segment = segments[i];
    if (segment['learnable'] != true) continue;
    final punctuation = StringBuffer();
    for (final next in segments.skip(i + 1)) {
      if (next['learnable'] == true || next['missing'] == true) break;
      punctuation.write(next['text'] as String? ?? '');
    }
    words.add(
      LearningWord(
        text: segment['text'] as String? ?? '',
        primaryCode: (segment['primaryCode'] as String? ?? '').toLowerCase(),
        codes: (segment['codes'] as List? ?? const [])
            .whereType<String>()
            .map((code) => code.toLowerCase())
            .toList(),
        isPhrase: segment['isPhrase'] == true,
        punctuation: punctuation.toString(),
      ),
    );
  }
  return words;
}
