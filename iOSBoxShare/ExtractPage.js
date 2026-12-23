// Safari invokes this packaged script only when the user selects Fugue (夜奔) in Share.
var ExtensionPreprocessingJS = {
    run: function (arguments) {
        try {
            var maxChars = 60000;
            var maxURLChars = 8192;
            var passNodeBudget = 12000;
            var wasTruncated = false;
            var hiddenCache = typeof WeakMap === "function" ? new WeakMap() : null;

            var excludedTags = {
                SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, NAV: 1, HEADER: 1,
                FOOTER: 1, FORM: 1, INPUT: 1, TEXTAREA: 1, SELECT: 1, SVG: 1, TEMPLATE: 1, ASIDE: 1
            };
            var blockTags = {
                P: 1, DIV: 1, H1: 1, H2: 1, H3: 1, H4: 1, H5: 1, H6: 1,
                LI: 1, TR: 1, BLOCKQUOTE: 1, SECTION: 1, ARTICLE: 1, PRE: 1
            };

            function tagNameOf(el) {
                return el && el.tagName ? String(el.tagName).toUpperCase() : "";
            }

            function isTransparentColor(value) {
                if (typeof value !== "string") return false;
                var normalized = value.trim().toLowerCase();
                if (!normalized) return false;
                if (normalized === "transparent") return true;
                var m = /^(?:rgba|hsla)\([^,]+,[^,]+,[^,]+,\s*([0-9.]+)\s*\)$/.exec(normalized);
                if (m) return parseFloat(m[1]) < 0.01;
                var alpha = /\/\s*([0-9.]+)(%)?\s*\)$/.exec(normalized);
                if (alpha) return parseFloat(alpha[1]) < (alpha[2] ? 1 : 0.01);
                return false;
            }

            function isZeroDimension(value) {
                return typeof value === "string" && /^\s*0(?:\.0+)?(?:px)?\s*$/i.test(value);
            }

            function isNodeSelfHidden(el) {
                if (!el || el.nodeType !== 1) return false;
                if (hiddenCache && hiddenCache.has(el)) return hiddenCache.get(el);
                var hidden = false;
                if (el.hidden) {
                    hidden = true;
                } else if (el.getAttribute) {
                    var ariaHidden = el.getAttribute("aria-hidden");
                    if (ariaHidden && String(ariaHidden).toLowerCase() === "true") {
                        hidden = true;
                    } else {
                        var inlineStyle = el.getAttribute("style");
                        if (inlineStyle && /(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0(?:\.0+[0-4]?\d*)?(?:\s*!important)?\s*(?:;|$)|clip-path\s*:\s*inset\(\s*100%)/i.test(inlineStyle)) {
                            hidden = true;
                        }
                    }
                }
                if (!hidden && el.style) {
                    if (el.style.display === "none" || el.style.visibility === "hidden") {
                        hidden = true;
                    } else if (typeof el.style.opacity === "string" && el.style.opacity.length > 0) {
                        var inlineOpacity = parseFloat(el.style.opacity);
                        if (!isNaN(inlineOpacity) && inlineOpacity < 0.05) hidden = true;
                    }
                }
                if (!hidden && typeof window !== "undefined" && window.getComputedStyle) {
                    try {
                        var cs = window.getComputedStyle(el);
                        if (cs) {
                            if (cs.display === "none" || cs.visibility === "hidden") {
                                hidden = true;
                            } else if (typeof cs.opacity === "string" && cs.opacity.length > 0) {
                                var computedOpacity = parseFloat(cs.opacity);
                                if (!isNaN(computedOpacity) && computedOpacity < 0.05) hidden = true;
                            }
                            if (!hidden && /^(?:absolute|fixed)$/.test(cs.position)) {
                                hidden = [cs.left, cs.top].some(function (offset) {
                                    return /^-\d+(?:\.\d+)?px$/.test(offset) && parseFloat(offset) <= -4096;
                                });
                            }
                            if (!hidden && /^rect\(\s*0(?:px)?(?:[\s,]+0(?:px)?){3}\s*\)$/i.test(cs.clip || "")) {
                                hidden = true;
                            }
                            if (!hidden && isTransparentColor(cs.color)) {
                                hidden = true;
                            }
                            if (!hidden) {
                                var clipPath = cs.clipPath || cs.webkitClipPath || "";
                                if (typeof clipPath === "string" && /inset\(\s*100%/i.test(clipPath)) {
                                    hidden = true;
                                }
                            }
                            if (!hidden) {
                                var ov = String(cs.overflow || "").toLowerCase();
                                var ovX = String(cs.overflowX || "").toLowerCase();
                                var ovY = String(cs.overflowY || "").toLowerCase();
                                var clipsX = ov === "hidden" || ov === "clip" || ovX === "hidden" || ovX === "clip";
                                var clipsY = ov === "hidden" || ov === "clip" || ovY === "hidden" || ovY === "clip";
                                if ((clipsX && isZeroDimension(cs.width)) || (clipsY && isZeroDimension(cs.height))) {
                                    hidden = true;
                                }
                            }
                        }
                    } catch (_) {}
                }
                if (hiddenCache) hiddenCache.set(el, hidden);
                return hidden;
            }

            function isZeroFontForText(el) {
                if (!el || el.nodeType !== 1) return false;
                if (typeof window !== "undefined" && window.getComputedStyle) {
                    try {
                        var cs = window.getComputedStyle(el);
                        if (cs && typeof cs.fontSize === "string" && cs.fontSize.length > 0) {
                            var size = parseFloat(cs.fontSize);
                            return !isNaN(size) && size < 1;
                        }
                    } catch (_) {}
                }
                var cur = el;
                var parentBudget = 128;
                while (cur && cur.nodeType === 1 && parentBudget-- > 0) {
                    if (cur.style && typeof cur.style.fontSize === "string" && cur.style.fontSize.length > 0) {
                        var s = parseFloat(cur.style.fontSize);
                        return !isNaN(s) && s < 1;
                    }
                    if (cur.getAttribute) {
                        var st = cur.getAttribute("style");
                        var m = st && /(?:^|;)\s*font-size\s*:\s*([^;]+)/i.exec(st);
                        if (m) {
                            var parsed = parseFloat(m[1]);
                            return !isNaN(parsed) && parsed < 1;
                        }
                    }
                    cur = cur.parentElement || cur.parentNode;
                }
                return false;
            }

            function normalizeSegments(segments) {
                var merged = [];
                for (var i = 0; i < segments.length; i++) {
                    var seg = segments[i];
                    if (!seg.text) continue;
                    if (merged.length > 0 && merged[merged.length - 1].kind === seg.kind) {
                        merged[merged.length - 1].text += seg.text;
                    } else {
                        merged.push({ kind: seg.kind, text: seg.text });
                    }
                }
                var out = [];
                for (var j = 0; j < merged.length; j++) {
                    var item = merged[j];
                    var raw = item.text.replace(/\r\n?/g, "\n");
                    if (item.kind === "pre") {
                        raw = raw.replace(/^\n+|\n+$/g, "");
                        if (raw) out.push(raw);
                    } else if (item.kind === "code") {
                        if (raw) out.push(raw);
                    } else {
                        var prose = raw
                            .replace(/[ \t]+/g, " ")
                            .replace(/ *\n */g, "\n")
                            .replace(/\n{3,}/g, "\n\n");
                        if (prose) out.push(prose);
                    }
                }
                return out
                    .join("")
                    .replace(/^\n+|\s+$/g, "")
                    .replace(/^ +/, function (m) {
                        return merged.length > 0 && (merged[0].kind === "pre" || merged[0].kind === "code") ? m : "";
                    });
            }

            function extractFromNode(rootNode, budget) {
                var activeBudget = budget || { remaining: passNodeBudget };
                if (!rootNode || isNodeSelfHidden(rootNode)) {
                    return { text: "", truncated: false };
                }
                var children = rootNode.childNodes;
                if (!children || typeof children.length !== "number") {
                    var fallbackRaw = String(rootNode.textContent || "").slice(0, maxChars + 1).replace(/\r\n?/g, "\n");
                    var rootTag = tagNameOf(rootNode);
                    if (rootTag === "PRE" || rootTag === "CODE") {
                        return { text: fallbackRaw.replace(/^\n+|\s+$/g, ""), truncated: false };
                    }
                    return {
                        text: fallbackRaw.replace(/[ \t]+/g, " ").replace(/ *\n */g, "\n").replace(/\n{3,}/g, "\n\n").trim(),
                        truncated: false
                    };
                }

                var segments = [];
                var totalLen = 0;
                var hitLimit = false;
                var rootIsPre = tagNameOf(rootNode) === "PRE";
                var rootIsCode = tagNameOf(rootNode) === "CODE";
                var stack = [{ type: "node", node: rootNode, inPre: rootIsPre, inCode: rootIsCode, isRoot: true }];

                function pushSegment(kind, str) {
                    if (!str) return;
                    segments.push({ kind: kind, text: str });
                    totalLen += str.length;
                }

                while (stack.length > 0) {
                    var item = stack.pop();
                    if (item.type === "sep") {
                        pushSegment(item.kind, item.text);
                        continue;
                    }
                    var node = item.node;
                    if (!node) continue;
                    if (activeBudget.remaining-- <= 0) {
                        hitLimit = true;
                        break;
                    }

                    if (node.nodeType === 3) {
                        var raw = node.nodeValue || "";
                        var available = Math.max(0, maxChars + 8193 - totalLen);
                        var val = raw.slice(0, available);
                        if (val.length < raw.length) hitLimit = true;
                        if (val) {
                            if (val.trim() && isZeroFontForText(node.parentElement || node.parentNode)) {
                                continue;
                            }
                            if (item.inPre) {
                                pushSegment("pre", val);
                            } else if (item.inCode) {
                                pushSegment("code", val);
                            } else {
                                pushSegment("prose", val.replace(/[\r\n\t]+/g, " "));
                            }
                            if (totalLen > maxChars + 8192) {
                                hitLimit = true;
                                break;
                            }
                        }
                    } else if (node.nodeType === 1) {
                        var tag = tagNameOf(node);
                        if (!item.isRoot && (excludedTags[tag] || isNodeSelfHidden(node))) {
                            continue;
                        }
                        if (tag === "BR") {
                            pushSegment(item.inPre ? "pre" : "prose", "\n");
                            continue;
                        }
                        var nextInPre = item.inPre || tag === "PRE";
                        var nextInCode = item.inCode || tag === "CODE";
                        var isBlock = !item.isRoot && !!blockTags[tag];

                        if (isBlock) {
                            if (item.inPre && tag !== "PRE") {
                                stack.push({ type: "sep", kind: "pre", text: "\n" });
                            } else {
                                stack.push({ type: "sep", kind: "prose", text: "\n\n" });
                            }
                        }

                        var kids = node.childNodes;
                        if (kids && kids.length) {
                            var remainingNodes = Math.max(0, activeBudget.remaining - stack.length);
                            if (kids.length > remainingNodes) hitLimit = true;
                            for (var k = Math.min(kids.length, remainingNodes) - 1; k >= 0; k--) {
                                stack.push({
                                    type: "node",
                                    node: kids[k],
                                    inPre: nextInPre,
                                    inCode: nextInCode,
                                    isRoot: false
                                });
                            }
                        }

                        if (isBlock && (!item.inPre || tag === "PRE")) {
                            pushSegment("prose", "\n\n");
                        }
                    }
                }

                return { text: normalizeSegments(segments), truncated: hitLimit };
            }

            var fullSelection = String((window.getSelection && window.getSelection()) || "");
            var rawSelection = fullSelection.slice(0, maxChars + 1);
            var text = "";
            if (rawSelection.trim()) {
                wasTruncated = rawSelection.length < fullSelection.length;
                text = rawSelection
                    .replace(/\r\n?/g, "\n")
                    .replace(/\n{3,}/g, "\n\n")
                    .replace(/^\n+|\s+$/g, "");
            } else {
                var topArticles = [];
                var mainEl = null;
                var roleMain = null;
                var discoveryBudget = 10000;
                var root = document.documentElement || document.body;
                var pending = root ? [{ node: root, inArticle: false }] : [];
                var discoveryTruncated = false;
                while (pending.length && discoveryBudget > 0) {
                    var entry = pending.pop();
                    discoveryBudget--;
                    var el = entry.node;
                    if (!el || el.nodeType !== 1) continue;
                    var tag = tagNameOf(el);
                    if (excludedTags[tag] || isNodeSelfHidden(el)) continue;
                    if (!mainEl && tag === "MAIN") mainEl = el;
                    if (!roleMain && el.getAttribute && el.getAttribute("role") === "main") roleMain = el;
                    if (!entry.inArticle && tag === "ARTICLE") {
                        if (topArticles.length < 128) topArticles.push(el);
                        else discoveryTruncated = true;
                    }
                    var children = el.childNodes || [];
                    var slots = Math.min(children.length, Math.max(0, discoveryBudget - pending.length));
                    if (slots < children.length) discoveryTruncated = true;
                    for (var k = slots - 1; k >= 0; k--) {
                        pending.push({ node: children[k], inArticle: entry.inArticle || tag === "ARTICLE" });
                    }
                }
                mainEl = mainEl || roleMain;

                var substantiveTexts = [];
                var cumulativeSubstantiveLen = 0;
                var bestArticleText = "";
                var articleTruncated = false;
                var articleBudget = { remaining: passNodeBudget };
                for (var m = 0; m < topArticles.length; m++) {
                    var extracted = extractFromNode(topArticles[m], articleBudget);
                    if (extracted.truncated) articleTruncated = true;
                    if (extracted.text.length > bestArticleText.length) {
                        bestArticleText = extracted.text;
                    }
                    if (extracted.text.length >= 120) {
                        substantiveTexts.push(extracted.text);
                        cumulativeSubstantiveLen += extracted.text.length;
                        if (cumulativeSubstantiveLen > maxChars + 8192) {
                            articleTruncated = true;
                            break;
                        }
                    }
                }

                var candidateArticleText = substantiveTexts.length > 0
                    ? substantiveTexts.join("\n\n")
                    : bestArticleText;

                var bodyEl = (document.body && !isNodeSelfHidden(document.body))
                    ? document.body
                    : document.documentElement;

                var chosenText = candidateArticleText;
                var chosenTruncated = articleTruncated;

                if (!chosenText || chosenText.length < 120) {
                    var fallbackRoot = mainEl || bodyEl;
                    if (fallbackRoot) {
                        var fb = extractFromNode(fallbackRoot, { remaining: passNodeBudget });
                        if (fb.text.length === 0 && fallbackRoot !== bodyEl && bodyEl) {
                            fb = extractFromNode(bodyEl, { remaining: passNodeBudget });
                        }
                        if (fb.text.length > chosenText.length) {
                            chosenText = fb.text;
                            chosenTruncated = fb.truncated;
                        }
                    }
                } else if (mainEl) {
                    var mainExtracted = extractFromNode(mainEl, { remaining: passNodeBudget });
                    if (mainExtracted.text.length > chosenText.length * 2.5) {
                        chosenText = mainExtracted.text;
                        chosenTruncated = mainExtracted.truncated;
                    }
                }

                text = chosenText;
                wasTruncated = discoveryTruncated || chosenTruncated;
            }

            if (text.length > maxChars) {
                wasTruncated = true;
                text = text.slice(0, maxChars);
            }
            var pageTitle = String(document.title || "").slice(0, 300);
            var pageURL = String(document.URL || (window.location && window.location.href) || "");
            if (pageURL.length > maxURLChars) pageURL = "";
            arguments.completionFunction({
                title: pageTitle,
                url: pageURL,
                text: text,
                truncated: wasTruncated
            });
        } catch (e) {
            arguments.completionFunction({
                title: String((document && document.title) || "").slice(0, 300),
                url: "",
                text: "",
                truncated: false
            });
        }
    }
};
