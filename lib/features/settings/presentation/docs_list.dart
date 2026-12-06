import 'package:flutter/material.dart';
import '../../../app/app.dart';
import 'widgets/settings_widgets.dart';

/// 使用文档：按功能域分组，组内展开查看条目
class DocsList extends StatelessWidget {
  const DocsList({super.key});

  static const _docsData = <DocsSection>[
    DocsSection(icon: Icons.chat_bubble_outline, title: '对话', items: [
      DocsItem('多会话管理', '左侧抽屉管理历史对话，切换、重命名、删除'),
      DocsItem('分支系统', '长按消息创建分支、回溯、编辑、重试，顶部切换'),
      DocsItem('上下文压缩', '对话过长时自动总结，输入 /压缩 手动触发'),
      DocsItem('消息编辑', '长按编辑后重发，自动创建分支保留原对话'),
      DocsItem('撤销回溯', '回溯后可一键撤销，文件操作协同回滚'),
      DocsItem('附件发送', '+ 号添加图片和文档，支持多文件同时发送'),
      DocsItem('流式输出', '逐字显示，可随时中断，中断后可继续'),
      DocsItem('思考模式', 'AI 推理过程以折叠卡片展示在回复上方'),
      DocsItem('消息渲染', 'Markdown 排版 + 代码高亮 + LaTeX 数学公式'),
      DocsItem('复制 / 重命名', '长按气泡复制内容，长按会话重命名'),
      DocsItem('自动滚动', '回复时自动跟随，手动上滑暂停，滑回底恢复'),
      DocsItem('Token 用量', '输入框下方显示用量 — 充裕/良好/紧张/临界'),
    ]),
    DocsSection(icon: Icons.mic, title: '语音', items: [
      DocsItem('实时 TTS', '开启后 AI 回复按句流式播报，可随时停止，低延迟预取'),
      DocsItem('语音克隆', '上传 10s~5min 样本音频，克隆自定义声音'),
      DocsItem('AI 语音设计', '自然语言描述声线特征，自动生成定制声音'),
      DocsItem('语音历史', '所有合成音频自动保存，支持回放导出'),
    ]),
    DocsSection(icon: Icons.language, title: '浏览器', items: [
      DocsItem('内置浏览器', '多标签页、地址栏搜索、常规网页浏览'),
      DocsItem('Web Agent', 'AI 自主操控浏览器完成登录、填表、采集等任务'),
      DocsItem('浏览器工具', '点击/输入/滚动/截图/执行JS 等 16 种自动化操作'),
    ]),
    DocsSection(icon: Icons.auto_awesome, title: 'AI 工具箱', items: [
      DocsItem('图片生成', '文生图、图生图，多种比例风格，一次最多 9 张'),
      DocsItem('视频生成', '文生视频、图生视频、首尾帧、人物参考、模板'),
      DocsItem('音乐生成', '文生音乐、填词、伴奏、歌曲翻唱'),
      DocsItem('语音合成', '长文本异步合成，多音色切换'),
      DocsItem('图像理解', '上传图片让 AI 分析描述内容'),
      DocsItem('生成历史', '图片/视频/音乐独立历史页，预览回放保存'),
    ]),
    DocsSection(icon: Icons.folder_outlined, title: '文件系统', items: [
      DocsItem('工作目录', '设置中通过 SAF 授权外部存储目录'),
      DocsItem('文件工具', '读/写/改/删/移动/追加/列目录/glob/grep/创建目录'),
      DocsItem('文件回溯', '消息回溯时自动回滚 AI 所做的文件变更'),
      DocsItem('文件树', '顶部文件夹图标浏览工作目录结构'),
      DocsItem('Python 执行', '工作区自动镜像进沙箱，可直接相对路径读写，新增/修改文件执行后回写'),
    ]),
    DocsSection(icon: Icons.search, title: '信息检索', items: [
      DocsItem('联网搜索', 'multi-search 技能：多引擎交叉检索 + 去重验证'),
      DocsItem('网页抓取', 'fetchUrl 读取网页：HTTP 直取，JS 页面自动无头渲染'),
      DocsItem('天气查询', '全球城市实时天气，7日预报/逐小时/AQI/预警'),
      DocsItem('世界时钟', '全球任意时区精确时间，自动使用设备时区'),
    ]),
    DocsSection(icon: Icons.phone_android, title: '手机原生', items: [
      DocsItem('通讯录', '搜索、查看详情、新建联系人'),
      DocsItem('日历', '查询日程、创建事件、删除事件'),
      DocsItem('电话', '拨打电话（需确认）、通话记录'),
      DocsItem('短信', '读取收件箱、发送短信（需确认）'),
      DocsItem('定位', '获取当前 GPS 位置'),
      DocsItem('通知监听', '读取其他 App 通知内容（需系统设置授权）'),
    ]),
    DocsSection(icon: Icons.psychology, title: '智能体', items: [
      DocsItem('用户记忆', '自动学习偏好习惯，注入提示词。在设置中可查看和管理'),
      DocsItem('定时任务', '一次性/周期/倒计时，任务中心与对话创建，独立任务线程，仅在 App 运行中执行'),
      DocsItem('Python 脚本库', '设置 → Python 脚本：保存常用代码，手动运行、运行历史、定时执行（仅 App 运行中）'),
      DocsItem('MCP 协议', 'JSON 模板一键配置，动态发现远程工具并注入对话'),
      DocsItem('技能系统', '兼容 Claude Code SKILL.md，意图匹配自动激活'),
      DocsItem('Hook 中间件', '8 个生命周期钩子 + 6 个内置安全处理器'),
      DocsItem('风险管控', '安全/标准/宽松三档，独立阻断确认阈值'),
    ]),
    DocsSection(icon: Icons.tips_and_updates, title: '提示', items: [
      DocsItem('提示词优化', '输入框右侧魔法棒，AI 帮你优化措辞再发送'),
      DocsItem('快捷回溯', '每条用户气泡上都有回溯按钮'),
      DocsItem('模型与参数', '设置中切换模型、温度、Token、思考预算'),
      DocsItem('双密钥', '标准 API Key + Token 套餐 Key 可切换'),
      DocsItem('主题与语言', '深色/浅色、中文/英文随时切换'),
      DocsItem('输入优化', '点击输入框才弹键盘，切 Tab 自动收起，输入框紧贴键盘'),
    ]),
  ];

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final titleColor = isDark ? PixelTheme.darkPrimaryText : PixelTheme.primaryText;
    final bodyColor = isDark ? PixelTheme.darkSecondaryText : PixelTheme.secondaryText;
    final mutedColor = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final s in _docsData) ...[
          SettingsGroup(children: [
            Theme(
              data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 0),
                childrenPadding: const EdgeInsets.fromLTRB(16, 0, 14, 12),
                leading: Icon(s.icon, size: 18, color: isDark ? PixelTheme.darkPrimary : PixelTheme.primary),
                title: Text(s.title, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: titleColor)),
                shape: const Border(),
                collapsedShape: const Border(),
                children: s.items.map((item) => Padding(
                  padding: const EdgeInsets.only(bottom: 7),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Container(width: 4, height: 4, decoration: BoxDecoration(color: mutedColor, shape: BoxShape.circle)),
                      ),
                      const SizedBox(width: 8),
                      Expanded(child: RichText(text: TextSpan(
                        style: TextStyle(fontSize: 12.5, height: 1.65, color: bodyColor),
                        children: [
                          TextSpan(text: item.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                          TextSpan(text: '  ' + item.desc, style: TextStyle(color: mutedColor)),
                        ],
                      ))),
                    ],
                  ),
                )).toList(),
              ),
            ),
          ]),
          const SizedBox(height: 14),
        ],
      ],
    );
  }
}

class DocsSection {
  const DocsSection({required this.icon, required this.title, required this.items});
  final IconData icon;
  final String title;
  final List<DocsItem> items;
}

class DocsItem {
  const DocsItem(this.name, this.desc);
  final String name;
  final String desc;
}
