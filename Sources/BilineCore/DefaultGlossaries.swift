import Foundation

// MARK: - Open-Source Sanitized Starter Glossaries (GitHub-Safe) + Subtitle Edit Importer

public enum DefaultGlossaries {

    public static let aiVideoPack = GlossaryPack(
        id: GlossaryPack.defaultPack.id,
        name: "AI 视频与生成通用",
        notes: "开源基础词库 · 常见 AI 视频/图像/音频生成通用术语",
        isBuiltIn: true,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000)
    )

    public static let cinemaPack = GlossaryPack(
        id: "pack_cinema_builtin",
        name: "影视镜头与导演术语",
        notes: "开源基础词库 · 景别、运镜、调度与剪辑高频词",
        isBuiltIn: true,
        createdAt: Date(timeIntervalSince1970: 1_700_000_001)
    )

    public static let postProdPack = GlossaryPack(
        id: "pack_postprod_builtin",
        name: "达芬奇调色与后期制作",
        notes: "开源基础词库 · 剪辑、调色、三维与声音后期术语",
        isBuiltIn: true,
        createdAt: Date(timeIntervalSince1970: 1_700_000_002)
    )

    public static let publicStarterPacks: [GlossaryPack] = [
        aiVideoPack,
        cinemaPack,
        postProdPack,
    ]

    /// Clean, de-personalized open-source starter entries safe for public GitHub distribution (~100 universal entries).
    public static let publicStarterEntries: [GlossaryEntry] = {
        func make(_ packId: String, _ src: String, _ tgt: String, _ policy: GlossaryPolicy? = nil, _ notes: String = "") -> GlossaryEntry {
            let resolvedPolicy = policy ?? (src.caseInsensitiveCompare(tgt) == .orderedSame ? .keepOriginal : .forceTranslate)
            return GlossaryEntry(packId: packId, sourceTerm: src, targetTerm: tgt, policy: resolvedPolicy, scope: .global, notes: notes)
        }

        let ai = aiVideoPack.id
        let cine = cinemaPack.id
        let post = postProdPack.id

        return [
            // AI Video & Generation (Universal Public)
            make(ai, "Midjourney", "Midjourney"),
            make(ai, "Kling", "可灵"),
            make(ai, "Runway", "Runway"),
            make(ai, "Veo", "Veo"),
            make(ai, "Suno", "Suno"),
            make(ai, "FLUX", "FLUX"),
            make(ai, "Ideogram", "Ideogram"),
            make(ai, "ElevenLabs", "ElevenLabs"),
            make(ai, "Topaz", "Topaz"),
            make(ai, "LoRA", "LoRA"),
            make(ai, "ControlNet", "ControlNet"),
            make(ai, "Text-to-Video", "文生视频"),
            make(ai, "Image-to-Video", "图生视频"),
            make(ai, "Video-to-Video", "视频生视频"),
            make(ai, "Keyframe", "关键帧"),
            make(ai, "Prompt", "提示词"),
            make(ai, "Negative Prompt", "反向提示词"),
            make(ai, "Random Seed", "随机种子"),
            make(ai, "Upscale", "高清放大"),
            make(ai, "Inpaint", "局部重绘"),
            make(ai, "Outpaint", "外扩补边"),
            make(ai, "Reframe", "生成式改画幅"),
            make(ai, "Lipsync", "口型同步"),
            make(ai, "Start Frame", "首帧"),
            make(ai, "End Frame", "尾帧"),
            make(ai, "Video Extension", "视频延长"),
            make(ai, "Relight", "重新打光"),
            make(ai, "FPS Boost", "AI 补帧"),
            make(ai, "Character Sheet", "角色设定表"),
            make(ai, "Turnaround", "角色三视图"),
            make(ai, "Moodboard", "风格板"),
            make(ai, "Style Reference", "风格参考"),
            make(ai, "Character Reference", "角色参考"),
            make(ai, "Character Consistency", "角色一致性"),
            make(ai, "Temporal Consistency", "时序连贯性"),
            make(ai, "Artifact", "伪影"),
            make(ai, "Hallucination", "模型幻觉"),
            make(ai, "Morphing", "形变串味"),
            make(ai, "Flickering", "画面闪烁"),
            make(ai, "Uncanny Valley", "恐怖谷效应"),
            make(ai, "Plastic Look", "塑料感"),

            // Cinematography & Directing
            make(cine, "Anamorphic", "变形宽银幕"),
            make(cine, "Bokeh", "焦外散景"),
            make(cine, "Lens Flare", "镜头眩光"),
            make(cine, "Shallow Depth of Field", "浅景深"),
            make(cine, "Deep Focus", "深焦"),
            make(cine, "Rack Focus", "移焦"),
            make(cine, "Focus Pull", "跟焦移焦"),
            make(cine, "Field of View", "视场角"),
            make(cine, "Parallax", "空间视差"),
            make(cine, "Dolly In", "推镜"),
            make(cine, "Push In", "推近"),
            make(cine, "Dolly Out", "拉镜"),
            make(cine, "Pull Back", "拉远"),
            make(cine, "Dolly Zoom", "希区柯克变焦"),
            make(cine, "Crash Zoom", "急推变焦"),
            make(cine, "Whip Pan", "甩镜"),
            make(cine, "Tracking Shot", "跟拍镜头"),
            make(cine, "Reverse Tracking", "倒退跟拍"),
            make(cine, "Truck Left", "左横移"),
            make(cine, "Truck Right", "右横移"),
            make(cine, "Crane Shot", "摇臂升降镜头"),
            make(cine, "Pedestal", "垂直升降"),
            make(cine, "Orbit Shot", "环绕镜头"),
            make(cine, "Arc Shot", "弧形环绕镜头"),
            make(cine, "Handheld", "手持运镜"),
            make(cine, "Static Shot", "固定镜头"),
            make(cine, "Locked-Off", "锁死机位"),
            make(cine, "Establishing Shot", "建立镜头"),
            make(cine, "Extreme Wide Shot", "大远景"),
            make(cine, "Wide Shot", "全景"),
            make(cine, "Medium Shot", "中景"),
            make(cine, "Medium Close-Up", "中近景"),
            make(cine, "Close-Up", "特写"),
            make(cine, "Extreme Close-Up", "大特写"),
            make(cine, "Two-Shot", "双人镜头"),
            make(cine, "Over-the-Shoulder", "过肩镜头"),
            make(cine, "POV", "主观视角"),
            make(cine, "Low Angle", "低机位仰拍"),
            make(cine, "High Angle", "高机位俯拍"),
            make(cine, "Overhead Shot", "正俯拍上帝视角"),
            make(cine, "Dutch Angle", "荷兰角"),
            make(cine, "Shot Reverse Shot", "正反打"),
            make(cine, "180-Degree Rule", "180度轴线原则"),
            make(cine, "Eyeline Match", "视线匹配"),
            make(cine, "Match Cut", "匹配剪辑"),
            make(cine, "Cut on Action", "动作匹配剪辑"),
            make(cine, "Jump Cut", "跳切"),
            make(cine, "Smash Cut", "硬切对比"),
            make(cine, "Long Take", "长镜头 (一镜到底)"),
            make(cine, "Cutaway", "切出镜头"),
            make(cine, "Sound Bridge", "声音桥 (J-cut / L-cut)"),
            make(cine, "Blocking", "走位调度"),
            make(cine, "Previs", "动态预演"),
            make(cine, "Whitebox", "白模预演"),
            make(cine, "Storyboard", "分镜脚本"),

            // Post-Production, Color Grading, 3D & Audio
            make(post, "DaVinci Resolve", "达芬奇 (DaVinci Resolve)"),
            make(post, "Color Grading", "艺术调色"),
            make(post, "Color Correction", "一级校色"),
            make(post, "LUT", "LUT"),
            make(post, "DCTL", "DCTL"),
            make(post, "Color Space Transform", "色彩空间转换 (CST)"),
            make(post, "CST", "CST 色彩空间转换"),
            make(post, "Node Tree", "调色节点树"),
            make(post, "Power Window", "Power Window 调色遮罩"),
            make(post, "Halation", "胶片辉光"),
            make(post, "Film Grain", "胶片颗粒"),
            make(post, "Timeline", "时间线"),
            make(post, "B-roll", "B-roll 空镜"),
            make(post, "A-roll", "A-roll 主镜头"),
            make(post, "Cross Dissolve", "交叉叠化"),
            make(post, "Speed Ramp", "非线性变速"),
            make(post, "Motion Blur", "动态模糊"),
            make(post, "Blender", "Blender"),
            make(post, "Mixamo", "Mixamo"),
            make(post, "Foley", "拟音音效"),
            make(post, "LUFS", "LUFS 响度"),
            make(post, "Stems", "分轨音频"),
            make(post, "OpenAI", "OpenAI"),
            make(post, "ChatGPT", "ChatGPT"),
            make(post, "Claude", "Claude"),
            make(post, "Gemini", "Gemini"),
        ]
    }()

    /// Default Subtitle Edit Settings.json location on macOS (no hardcoded user path).
    public static func defaultSubtitleEditSettingsURL() -> URL? {
        #if BILINE_OFFLINE_TESTS
        return nil
        #else
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let url = appSupport.appendingPathComponent("Subtitle Edit/Settings.json")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
        #endif
    }

    /// Parses Subtitle Edit's Settings.json glossary (`AutoTranslate.LlamaCppAdvanced.Glossary`) into GlossaryEntry rows.
    public static func parseSubtitleEditSettingsJSON(at url: URL, targetPackId: String) throws -> [GlossaryEntry] {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let autoTranslate = root["AutoTranslate"] as? [String: Any] else {
            return []
        }
        var rawText = ""
        if let llama = autoTranslate["LlamaCppAdvanced"] as? [String: Any],
           let g = llama["Glossary"] as? String, !g.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawText = g
        }
        guard !rawText.isEmpty else { return [] }

        var results: [GlossaryEntry] = []
        var seen = Set<String>()
        for rawLine in rawText.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let eqRange = line.range(of: "=") else { continue }
            let src = line[..<eqRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let tgt = line[eqRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !src.isEmpty else { continue }
            let key = src.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            let finalTgt = tgt.isEmpty ? src : tgt
            let policy: GlossaryPolicy = (src.caseInsensitiveCompare(finalTgt) == .orderedSame) ? .keepOriginal : .forceTranslate
            results.append(GlossaryEntry(
                packId: targetPackId,
                sourceTerm: src,
                targetTerm: finalTgt,
                policy: policy,
                scope: .global,
                notes: "导入自 Subtitle Edit"
            ))
        }
        return results
    }
}
