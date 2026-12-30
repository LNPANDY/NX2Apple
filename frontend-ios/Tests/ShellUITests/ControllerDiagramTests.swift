import CoreGraphics
@testable import PadDiagram
import Testing
@testable import ShellUI

@Suite struct ControllerDiagramTests {
    @Test func exactDevicesAndCompatibilityModes() {
        #expect(PadModel.match(vendor: 0x054c, product: 0x0df2, name: "Wireless Controller") == .dualSense)
        #expect(PadModel.match(vendor: 0x054c, product: 0x09cc, name: "Xbox") == .dualShock)
        #expect(PadModel.match(vendor: 0x057e, product: 0x2009, name: "") == .pro)
        #expect(PadModel.match(vendor: 0x045e, product: 0x0b05, name: "") == .xbox)
        #expect(PadModel.match(vendor: 0x9999, product: 0x0df2, name: "Wireless Controller") == .generic)
        #expect(PadModel.match(name: "Wireless Controller", profile: .dualShock) == .dualShock)
        #expect(PadModel.match(name: "DualSense Edge") == .dualSense)
        #expect(PadModel.match(name: "", category: "Nintendo Switch Joy-Con (L/R)") == .joyCons)
        #expect(PadModel.match(name: "Nintendo Switch 2 Pro Controller") == .pro2)
        #expect(PadModel.match(name: "Joy-Con 2 (L/R)") == .joyCons2)
        for name in ["Backbone One", "Razer Kishi V2", "GameSir G8 Galileo", "GameSir X2"] {
            #expect(PadModel.match(name: name, category: "Xbox One", profile: .xbox) == .grip)
        }
        #expect(PadModel.match(name: "GameSir T4", southLabel: "A") == .xbox)
        #expect(PadModel.match(name: "Wireless Controller", southLabel: "B") == .pro)
        #expect(PadModel.match(name: "Wireless Controller", southLabel: "Cross") == .dualSense)
        #expect(PadModel.match(name: "", southLabel: "xmark.circle.fill") == .dualSense)
        #expect(PadModel.match(name: "", southLabel: "a.circle") == .xbox)
    }

    @Test func automaticSelectionFollowsConnectionsAndManualSelectionOnlyChangesTheDrawing() {
        var choice = DiagramChoice()
        let elite = PadFeatures(.xbox, paddles: ["P1", "P2"])
        #expect(choice.model(whileDisconnected) == .generic)
        #expect(choice.back(elite) == ["P1", "P2"])
        #expect(choice.back(PadFeatures(.xbox)).isEmpty)
        choice.step(-1)
        #expect(choice.model(elite) == .joyCons2)
        #expect(choice.back(elite) == ["GR", "GL"])
        choice.rear = true
        choice.step(1)
        #expect(choice.override == nil && !choice.rear)
        #expect(choice.model(PadFeatures(.dualShock)) == .dualShock)
        #expect(choice.model(whileDisconnected) == .generic)
    }

    private var whileDisconnected: PadFeatures { PadFeatures(.generic) }

    @Test func changingAFallbackDrawingKeepsOnlyTheConnectedPadsRearInputs() {
        var choice = DiagramChoice()
        let unknown = PadFeatures(.generic, paddles: ["BackL", "BackR2"])
        #expect(choice.back(unknown) == unknown.paddles)
        choice.override = .grip
        #expect(choice.back(unknown) == unknown.paddles)
        #expect(choice.back(whileDisconnected).isEmpty)
        choice.override = .pro2
        #expect(choice.back(unknown) == ["GR", "GL"])
        #expect(choice.back(unknown, mapping: false) == unknown.paddles)
    }

    @Test func rearButtonsMirrorTheHandsAndNeverOverlap() {
        let right = ["P1", "P2", "BackR", "BackR2", "GR"]
        for model in PadModel.allCases {
            for keys in [["GR", "GL"], ["P1", "P2"], ["BackL", "BackL2"], ["BackR2"],
                         ["P1", "P2", "P3", "P4", "BackL", "BackR", "BackL2", "BackR2"]] {
                var frames = [CGRect]()
                for key in keys {
                    let frame = RearDiagram.frame(key, buttons: keys, model: model)
                    #expect((frame.midX < 160) == right.contains(key), "\(model) \(key)")
                    #expect(!frames.contains(where: { $0.intersects(frame) }), "\(model) \(key)")
                    for x in [frame.minX, frame.midX, frame.maxX] {
                        for y in [frame.minY, frame.maxY] {
                            #expect(model.housing.contains(CGPoint(x: x, y: y)), "\(model) \(key) \(x), \(y)")
                        }
                    }
                    frames.append(frame)
                }
            }
        }
    }

    @Test func everyModelHitsAllSixteenSwitchPositionsAndLeavesTheCentreAlone() {
        for model in PadModel.allCases {
            for button in PadMap.buttons {
                let element = PadMap.element(of: button)!
                let frame = ControllerDiagram.frame(element, model: model)
                #expect(ControllerDiagram.nearest(to: frame.center, model: model) == element, "\(model) \(button)")
                #expect(frame.center.x > 0 && frame.center.x < 320 && frame.center.y > 0 && frame.center.y < 220)
            }
            #expect(ControllerDiagram.nearest(to: ControllerDiagram.frame(.home, model: model).center, model: model) == nil)
            if model.playStation || model.split {
                #expect(ControllerDiagram.nearest(to: CGPoint(x: 160, y: 73), model: model) == nil)
            }
        }
    }

    @Test func nintendoLabelsLightTheirOwnPositionsWithoutChangingMenuInput() {
        let pad = PadSnapshot(name: "Nintendo Switch Pro", pressed: [.a, .y, .up])
        #expect(pad.byPosition.pressed == [.b, .x, .up])
        #expect(pad.pressed == [.a, .y, .up])
        #expect(pad.closeLabel(on: .pro) == "B")
        #expect(pad.closeLabel(on: .dualSense) == "×")
        var grip = PadFeatures(.grip)
        grip.labelledFaces = true
        let held = PadSnapshot(pressed: [.b], features: grip)
        #expect(held.byPosition.pressed == [.a])
        #expect(held.closeLabel(on: .grip) == "A")
        #expect(PadSnapshot(name: "DualSense", pressed: [.a]).byPosition.pressed == [.a])
    }

    @Test func backButtonsAreSourcesOnlyAndDefaultToUnassigned() {
        var map = PadMap(["P1": "A", "Touchpad": "X", "GL": "none", "A": "GR"])
        #expect(map.envValue == nil)
        #expect(map.output(for: "GL") == "none")
        map.set("GL", to: "B")
        map.set("GR", to: "ZR")
        #expect(map.envValue == "GL=B,GR=ZR")
        #expect(PadMap.merged(global: map, game: ["GL": "none"]).envValue == "GR=ZR")
        #expect(PadMappingRows.global(map).filter { !$0.fromShell }.map(\.id) == ["GL", "GR"])
        #expect(PadMap.options.allSatisfy { !PadMap.rear.contains($0.id) })
        #expect(PadMap.inputGroups.flatMap(\.buttons).count == PadMap.sources.count)
    }
}
