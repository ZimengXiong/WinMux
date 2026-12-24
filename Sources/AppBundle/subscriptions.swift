import Common
import Foundation
import Network

private let maxQueuedEventsPerSubscriber = 256

private struct Subscriber {
    let events: Set<ServerEventType>
    let queue: AsyncStream<ServerEvent>.Continuation
}

@MainActor private var subscribers: [UniqueToken: Subscriber] = [:]

@MainActor
func handleSubscribeAndWaitTillError(_ connection: NWConnection, _ args: SubscribeCmdArgs) async {
    let id = UniqueToken()
    let (queuedEvents, queue) = AsyncStream<ServerEvent>.makeStream(bufferingPolicy: .bufferingNewest(maxQueuedEventsPerSubscriber))
    subscribers[id] = Subscriber(events: args.events, queue: queue)
    defer {
        subscribers.removeValue(forKey: id)
        queue.finish()
    }
    if args.sendInitial {
        let f = focus
        for eventType in args.events {
            let event: ServerEvent
            switch eventType {
                case .focusChanged:
                    event = .focusChanged(windowId: f.windowOrNil?.windowId, workspace: f.workspace.name)
                case .workspaceChanged:
                    event = .workspaceChanged(workspace: f.workspace.name, prevWorkspace: f.workspace.name)
                case .modeChanged:
                    event = .modeChanged(mode: activeMode)
                case .focusedMonitorChanged:
                    event = .focusedMonitorChanged(
                        workspace: f.workspace.name,
                        monitorId_oneBased: f.workspace.workspaceMonitor.monitorId_oneBased ?? 0,
                    )
                case .windowDetected, .bindingTriggered: continue
            }
            queue.yield(event)
        }
    }
    let delivery = Task { @MainActor in
        for await event in queuedEvents {
            if await connection.writeAtomic(event, jsonEncoder).error != nil {
                subscribers.removeValue(forKey: id)
                return
            }
        }
    }
    defer { delivery.cancel() }

    // Keep connection alive - wait for client to disconnect
    await connection.readTillError()
}

private let jsonEncoder: JSONEncoder = {
    let e = JSONEncoder()
    e.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
    return e
}()

func broadcastEvent(_ event: ServerEvent) {
    Task { @MainActor in
        for subscriber in subscribers.values where subscriber.events.contains(event.eventType) {
            subscriber.queue.yield(event)
        }
    }
}
