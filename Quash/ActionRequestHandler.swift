//
//  ActionRequestHandler.swift
//  Contrictor
//
//  Created by Andrew Hunter on 2026-03-19.
//


import Foundation
import AppKit

// MARK: - Action Request Handler
//
// This extension runs inside Finder when the user selects "Quash Video"
// from the context menu. Extensions can't run the full encoder pipeline
// (CPU/memory limits, no UI) so the handler opens the main Quash app
// and passes the selected file URLs via a custom URL scheme.
//
// URL format: quash://open?url=<percent-encoded-file-URL>&url=<...>

class ActionRequestHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        // Collect all video file URLs from the extension input items
        var fileURLs: [URL] = []

        for item in context.inputItems as? [NSExtensionItem] ?? [] {
            for provider in item.attachments ?? [] {
                // Load file URLs synchronously (extension context is short-lived)
                let semaphore = DispatchSemaphore(value: 0)
                provider.loadItem(forTypeIdentifier: "public.file-url", options: nil) { data, _ in
                    defer { semaphore.signal() }
                    if let url = data as? URL {
                        fileURLs.append(url)
                    } else if let data = data as? Data,
                              let url = URL(dataRepresentation: data, relativeTo: nil) {
                        fileURLs.append(url)
                    }
                }
                semaphore.wait()
            }
        }

        guard !fileURLs.isEmpty else {
            context.completeRequest(returningItems: [], completionHandler: nil)
            return
        }

        // Build a quash:// URL encoding all selected files
        var components = URLComponents()
        components.scheme = "quash"
        components.host   = "open"
        components.queryItems = fileURLs.map {
            URLQueryItem(name: "url", value: $0.absoluteString)
        }

        if let launchURL = components.url {
            // Open the main Quash app — NSWorkspace works from extensions
            NSWorkspace.shared.open(launchURL)
        }

        context.completeRequest(returningItems: [], completionHandler: nil)
    }
}