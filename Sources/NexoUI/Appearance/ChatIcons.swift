import AppKit

/// The drawings of a chat that the window did not have, in the same box of 24 with y pointing down.
enum ChatIcon: CaseIterable, Sendable {
    case clip, send, stop, working, lines, terminal, find, pencil, tool, chat, child, subagent
    case warning, retry, clock, close, check, copy, file, folder, globe
    case image, play, code, box, sound
    case lock, unlocked, bolt, star, filledStar, plus, down, right, unfold
    case compact, canvas, more, back

    var parts: [DeskIcon.Part] {
        switch self {
        case .clip: [Self.stroke(Self.clipPath)]
        case .send: [Self.stroke(DeskIcon.lines([(12, 19), (12, 5.5)], [(6.5, 11), (12, 5.5), (17.5, 11)]), 2.1)]
        case .stop: [DeskIcon.Part(path: DeskIcon.card(7, 7, 10, 10, radius: 2.2))]
        case .working:
            [Self.stroke(DeskIcon.circles(8.5, (12, 12)).copy(dashingWithPhase: 0, lengths: [3.7, 3]), 2)]
        case .lines: [Self.stroke(DeskIcon.lines([(4.5, 7), (19.5, 7)], [(4.5, 12), (19.5, 12)], [(4.5, 17), (19.5, 17)]))]
        case .terminal:
            [
                Self.stroke(DeskIcon.card(3.5, 4.5, 17, 15, radius: 3)),
                Self.stroke(DeskIcon.lines([(7.5, 9.5), (10, 12), (7.5, 14.5)], [(12.5, 15), (16, 15)])),
            ]
        case .find: [Self.stroke(DeskIcon.circles(6.5, (11, 11))), Self.stroke(DeskIcon.lines([(16, 16), (20.5, 20.5)]))]
        case .pencil: DeskIcon.pencil.parts
        case .tool: [Self.stroke(DeskIcon.lines([(8.5, 8), (4.5, 12), (8.5, 16)], [(15.5, 8), (19.5, 12), (15.5, 16)]))]
        case .chat:
            [Self.stroke(DeskIcon.path { drawing in
                drawing.addPath(DeskIcon.card(4, 5, 16, 11.5, radius: 3.5))
                drawing.addPath(DeskIcon.lines([(8.5, 16.5), (8.5, 20), (12.5, 16.5)]))
            })]
        case .child:
            [Self.stroke(DeskIcon.path { drawing in
                drawing.move(to: CGPoint(x: 6, y: 5))
                drawing.addArc(tangent1End: CGPoint(x: 6, y: 14), tangent2End: CGPoint(x: 18, y: 14), radius: 3)
                drawing.addLine(to: CGPoint(x: 18, y: 14))
                drawing.addPath(DeskIcon.lines([(14, 10), (18, 14), (14, 18)]))
            }, 2)]
        case .subagent:
            [
                Self.stroke(DeskIcon.circles(2, (7, 5.5), (7, 18.5), (17, 12))),
                Self.stroke(DeskIcon.path { drawing in
                    drawing.addPath(DeskIcon.lines([(7, 7.5), (7, 16.5)]))
                    drawing.move(to: CGPoint(x: 7, y: 8.5))
                    drawing.addArc(tangent1End: CGPoint(x: 7, y: 12), tangent2End: CGPoint(x: 15, y: 12), radius: 3)
                    drawing.addLine(to: CGPoint(x: 15, y: 12))
                }),
            ]
        case .warning:
            [
                Self.stroke(DeskIcon.path { drawing in
                    drawing.addLines(between: [CGPoint(x: 12, y: 4), CGPoint(x: 21, y: 19.5), CGPoint(x: 3, y: 19.5)])
                    drawing.closeSubpath()
                }, 2),
                Self.stroke(DeskIcon.lines([(12, 10), (12, 14.5)], [(12, 17), (12, 17.1)]), 2),
            ]
        case .retry:
            [
                Self.stroke(DeskIcon.path { drawing in
                    drawing.addArc(
                        center: CGPoint(x: 12, y: 12), radius: 7.5, startAngle: 0, endAngle: 1.744 * .pi, clockwise: false
                    )
                }, 2),
                Self.stroke(DeskIcon.lines([(19.5, 3.5), (19.5, 7.5), (15.5, 7.5)]), 2),
            ]
        case .clock:
            [Self.stroke(DeskIcon.circles(8.5, (12, 12)), 1.8), Self.stroke(DeskIcon.lines([(12, 7.5), (12, 12), (14.8, 13.8)]), 1.8)]
        case .close: [Self.stroke(DeskIcon.lines([(6.5, 6.5), (17.5, 17.5)], [(17.5, 6.5), (6.5, 17.5)]))]
        case .check: [Self.stroke(DeskIcon.lines([(5.5, 12.5), (9.5, 16.5), (18.5, 7.5)]), 2)]
        case .copy:
            [
                Self.stroke(DeskIcon.card(8.5, 8.5, 11, 11, radius: 2.5)),
                Self.stroke(DeskIcon.path { drawing in
                    drawing.move(to: CGPoint(x: 15.5, y: 8.5))
                    drawing.addArc(tangent1End: CGPoint(x: 15.5, y: 4.5), tangent2End: CGPoint(x: 10, y: 4.5), radius: 2.5)
                    drawing.addArc(tangent1End: CGPoint(x: 4.5, y: 4.5), tangent2End: CGPoint(x: 4.5, y: 10), radius: 2.5)
                    drawing.addArc(tangent1End: CGPoint(x: 4.5, y: 15.5), tangent2End: CGPoint(x: 8.5, y: 15.5), radius: 2.5)
                    drawing.addLine(to: CGPoint(x: 8.5, y: 15.5))
                }),
            ]
        case .file: [Self.stroke(Self.sheet)]
        case .folder: DeskIcon.folder.parts
        case .globe:
            [
                Self.stroke(DeskIcon.circles(8.5, (12, 12))),
                Self.stroke(DeskIcon.path { drawing in
                    let top = CGPoint(x: 12, y: 3.5), bottom = CGPoint(x: 12, y: 20.5)
                    drawing.addPath(DeskIcon.lines([(3.5, 12), (20.5, 12)]))
                    drawing.move(to: top)
                    drawing.addCurve(to: bottom, control1: CGPoint(x: 7.5, y: 8.5), control2: CGPoint(x: 7.5, y: 15.5))
                    drawing.addCurve(to: top, control1: CGPoint(x: 16.5, y: 15.5), control2: CGPoint(x: 16.5, y: 8.5))
                }),
            ]
        case .image:
            [
                Self.stroke(DeskIcon.card(3.5, 4.5, 17, 15, radius: 3)),
                Self.stroke(DeskIcon.circles(1.5, (8.8, 9.5))),
                Self.stroke(DeskIcon.lines([(4, 17), (9, 12.5), (12.5, 15.5), (15.5, 13), (20.5, 17)])),
            ]
        case .play:
            [
                Self.stroke(DeskIcon.card(3.5, 5.5, 17, 13, radius: 3)),
                Self.stroke(DeskIcon.path { drawing in
                    drawing.addLines(between: [CGPoint(x: 10.3, y: 9.5), CGPoint(x: 14.3, y: 12), CGPoint(x: 10.3, y: 14.5)])
                    drawing.closeSubpath()
                }),
            ]
        case .code:
            [
                Self.stroke(DeskIcon.lines([(8.5, 8), (4.5, 12), (8.5, 16)], [(15.5, 8), (19.5, 12), (15.5, 16)])),
                Self.stroke(DeskIcon.lines([(13.5, 5.5), (10.5, 18.5)])),
            ]
        case .box:
            [
                Self.stroke(DeskIcon.path { drawing in
                    drawing.addLines(between: [(12, 3.5), (19.5, 7.7), (19.5, 16.3), (12, 20.5), (4.5, 16.3), (4.5, 7.7)].map {
                        CGPoint(x: $0.0, y: $0.1)
                    })
                    drawing.closeSubpath()
                }),
                Self.stroke(DeskIcon.lines([(4.7, 7.8), (12, 12), (19.3, 7.8)], [(12, 12), (12, 20.3)])),
            ]
        case .sound:
            [Self.stroke(
                DeskIcon.lines([(5, 10), (5, 14)], [(9.7, 6.5), (9.7, 17.5)], [(14.3, 8.5), (14.3, 15.5)], [(19, 10.5), (19, 13.5)]), 1.8
            )]
        case .lock:
            [
                Self.stroke(DeskIcon.card(5.5, 10.5, 13, 9, radius: 2.5), 1.9),
                Self.stroke(DeskIcon.path { drawing in
                    drawing.move(to: CGPoint(x: 8.5, y: 10.5))
                    drawing.addLine(to: CGPoint(x: 8.5, y: 8))
                    drawing.addArc(center: CGPoint(x: 12, y: 8), radius: 3.5, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
                    drawing.addLine(to: CGPoint(x: 15.5, y: 10.5))
                }, 1.9),
            ]
        case .unlocked: [Self.stroke(Self.brokenShield, 1.9)]
        case .bolt:
            [Self.stroke(DeskIcon.path { drawing in
                drawing.addLines(between: [(13, 3.5), (5.5, 13.5), (11, 13.5), (10, 20.5), (17.5, 10.5), (12, 10.5)].map {
                    CGPoint(x: $0.0, y: $0.1)
                })
                drawing.closeSubpath()
            })]
        case .star: [Self.stroke(Self.starPath, 1.8)]
        case .filledStar: [DeskIcon.Part(path: Self.starPath), Self.stroke(Self.starPath, 1.8)]
        case .compact:
            [Self.stroke(DeskIcon.lines(
                [(12, 3.5), (12, 9.5)], [(9, 7), (12, 10), (15, 7)], [(12, 20.5), (12, 14.5)], [(9, 17), (12, 14), (15, 17)], [(4.5, 12), (19.5, 12)]
            ), 1.8)]
        case .canvas:
            [
                Self.stroke(DeskIcon.card(4, 4.5, 9, 8, radius: 2.2)), Self.stroke(DeskIcon.card(15.5, 4.5, 4.5, 8, radius: 2)),
                Self.stroke(DeskIcon.card(4, 15, 16, 4.5, radius: 2)),
            ]
        case .more: DeskIcon.dots.parts
        case .back: DeskIcon.back.parts
        case .plus: DeskIcon.plus.parts
        case .down: [Self.stroke(DeskIcon.lines([(7, 10), (12, 15), (17, 10)]))]
        case .right: [Self.stroke(DeskIcon.lines([(10, 7), (15, 12), (10, 17)]))]
        case .unfold: [Self.stroke(DeskIcon.lines([(8.5, 10), (12, 6.5), (15.5, 10)], [(8.5, 14), (12, 17.5), (15.5, 14)]))]
        }
    }

    @MainActor
    func draw(in rect: CGRect, color: NSColor, context: CGContext? = NSGraphicsContext.current?.cgContext) {
        guard let context, rect.width > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / DeskIcon.side, y: rect.height / DeskIcon.side)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        for part in parts {
            let paint = color.withAlphaComponent(color.alphaComponent * part.opacity).cgColor
            context.addPath(part.path)
            if let thickness = part.thickness {
                context.setLineWidth(thickness)
                context.setStrokeColor(paint)
                context.strokePath()
            } else {
                context.setFillColor(paint)
                context.fillPath()
            }
        }
    }

    private static func stroke(_ path: CGPath, _ thickness: CGFloat = 1.6) -> DeskIcon.Part {
        DeskIcon.Part(path: path, thickness: thickness)
    }

    private static var clipPath: CGPath {
        DeskIcon.path { drawing in
            let turn = CGFloat.pi / 4
            drawing.move(to: CGPoint(x: 19, y: 11.5))
            drawing.addArc(center: CGPoint(x: 9, y: 15.5), radius: 4.243, startAngle: turn, endAngle: turn * 5, clockwise: false)
            drawing.addArc(center: CGPoint(x: 15.5, y: 7), radius: 2.828, startAngle: turn * 5, endAngle: turn * 9, clockwise: false)
            drawing.addArc(center: CGPoint(x: 9, y: 15.5), radius: 1.414, startAngle: turn, endAngle: turn * 5, clockwise: false)
            drawing.addLine(to: CGPoint(x: 14.5, y: 8))
        }
    }

    private static var sheet: CGPath {
        DeskIcon.path { drawing in
            drawing.move(to: CGPoint(x: 5, y: 12))
            drawing.addArc(tangent1End: CGPoint(x: 5, y: 4), tangent2End: CGPoint(x: 12, y: 4), radius: 3)
            drawing.addArc(tangent1End: CGPoint(x: 19, y: 4), tangent2End: CGPoint(x: 19, y: 14), radius: 3)
            drawing.addLine(to: CGPoint(x: 19, y: 14))
            drawing.addLine(to: CGPoint(x: 13, y: 20))
            drawing.addArc(tangent1End: CGPoint(x: 5, y: 20), tangent2End: CGPoint(x: 5, y: 12), radius: 3)
            drawing.closeSubpath()
            drawing.move(to: CGPoint(x: 19, y: 14))
            drawing.addArc(tangent1End: CGPoint(x: 13, y: 14), tangent2End: CGPoint(x: 13, y: 20), radius: 3)
            drawing.addLine(to: CGPoint(x: 13, y: 20))
        }
    }

    private static var brokenShield: CGPath {
        DeskIcon.path { drawing in
            drawing.move(to: CGPoint(x: 12, y: 3.5))
            drawing.addLine(to: CGPoint(x: 19, y: 6))
            drawing.addLine(to: CGPoint(x: 19, y: 11.5))
            drawing.addCurve(to: CGPoint(x: 17, y: 17.2), control1: CGPoint(x: 19, y: 13.7), control2: CGPoint(x: 18.3, y: 15.7))
            drawing.move(to: CGPoint(x: 14.3, y: 19.4))
            drawing.addCurve(to: CGPoint(x: 12, y: 20.5), control1: CGPoint(x: 13.6, y: 19.8), control2: CGPoint(x: 12.8, y: 20.2))
            drawing.addCurve(to: CGPoint(x: 5, y: 11.5), control1: CGPoint(x: 7.8, y: 19), control2: CGPoint(x: 5, y: 15.8))
            drawing.addLine(to: CGPoint(x: 5, y: 6))
            drawing.addLine(to: CGPoint(x: 7.5, y: 5.1))
            drawing.addPath(DeskIcon.lines([(3.5, 3.5), (20.5, 20.5)]))
        }
    }

    private static var starPath: CGPath {
        DeskIcon.path { drawing in
            let points: [(CGFloat, CGFloat)] = [
                (12, 3.8), (14.5, 8.9), (20.1, 9.7), (16, 13.7), (17, 19.3), (12, 16.6), (7, 19.3), (8, 13.7), (3.9, 9.7), (9.5, 8.9),
            ]
            drawing.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
            drawing.closeSubpath()
        }
    }
}
