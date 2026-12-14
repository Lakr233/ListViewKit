//
//  SoftSpring.swift
//  ListViewKit
//

import CoreGraphics
import Foundation

/// Box2D semi-implicit 1D soft constraint shared by row springs and programmatic scrolling.
enum SoftConstraint {
    static func step(
        position: inout CGFloat, velocity: inout CGFloat, towards target: CGFloat,
        angularFrequency omega: CGFloat, dampingRatio zeta: CGFloat, deltaTime: TimeInterval
    ) {
        let h = CGFloat(deltaTime)
        guard h > 0, omega > 0 else { return }
        let k = omega * omega
        let gamma = 1 / (h * (2 * zeta * omega + h * k))
        let bias = h * k * gamma * (position - target)
        velocity += -(velocity + bias) / (1 + gamma)
        position += h * velocity
    }
}

struct SoftSpring {
    var angularFrequency: Double
    var dampingRatio: CGFloat
    var threshold: CGFloat
    private(set) var value: CGFloat = 0
    private(set) var velocity: CGFloat = 0
    private(set) var target: CGFloat = 0
    private(set) var completed: Bool = true

    mutating func setCurrent(_ value: CGFloat, velocity: CGFloat) {
        self.value = value
        self.velocity = velocity
        completed = false
    }

    mutating func setTarget(_ target: CGFloat) {
        self.target = target
        completed = false
    }

    mutating func update(withDeltaTime deltaTime: TimeInterval) {
        SoftConstraint.step(
            position: &value, velocity: &velocity, towards: target,
            angularFrequency: CGFloat(angularFrequency), dampingRatio: dampingRatio, deltaTime: deltaTime
        )
        if abs(value - target) <= threshold {
            value = target
            velocity = 0
            completed = true
        }
    }
}

struct SoftSpring2D {
    var x: SoftSpring
    var y: SoftSpring

    init(angularFrequency: Double, dampingRatio: CGFloat, threshold: CGFloat) {
        x = SoftSpring(angularFrequency: angularFrequency, dampingRatio: dampingRatio, threshold: threshold)
        y = SoftSpring(angularFrequency: angularFrequency, dampingRatio: dampingRatio, threshold: threshold)
    }

    var completed: Bool { x.completed && y.completed }

    mutating func setCurrent(_ value: CGPoint, vel: CGPoint) {
        x.setCurrent(value.x, velocity: vel.x)
        y.setCurrent(value.y, velocity: vel.y)
    }

    mutating func setTarget(_ target: CGPoint) {
        x.setTarget(target.x)
        y.setTarget(target.y)
    }

    mutating func update(withDeltaTime deltaTime: TimeInterval) {
        x.update(withDeltaTime: deltaTime)
        y.update(withDeltaTime: deltaTime)
    }
}
