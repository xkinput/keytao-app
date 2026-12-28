import CoreGraphics

struct CloudCardLayout {
    static let maximumWidth: CGFloat = 540
    static let padX: CGFloat = 10
    static let padY: CGFloat = 6
    static let itemGap: CGFloat = 6
    private static let rowGap: CGFloat = 5

    let size: CGSize
    let frames: [CGRect]
    let rowCount: Int
    let topRowY: CGFloat
    let dividerX: CGFloat
    let tabOrigin: CGPoint?

    init(widths: [CGFloat], maxWidth: CGFloat, iconWidth: CGFloat, tabWidth: CGFloat,
         rowHeight: CGFloat) {
        let cardMaxWidth = min(maxWidth, Self.maximumWidth)
        let rightLimit = cardMaxWidth - Self.padX
        let innerWidth = max(0, rightLimit - Self.padX)
        let rowStride = rowHeight + Self.rowGap
        let headerTabX = Self.padX + iconWidth + Self.itemGap
        let showsTab = !widths.isEmpty && headerTabX + tabWidth + Self.itemGap + 1 <= rightLimit
        dividerX = headerTabX + (showsTab ? tabWidth + Self.itemGap : 0)
        let headerEndX = dividerX + 1
        var frames: [CGRect] = []
        var row = 0
        var x = headerEndX + Self.itemGap
        var rightEdge = headerEndX

        for naturalWidth in widths {
            let width = min(naturalWidth.rounded(.up), innerWidth)
            if x + width > rightLimit {
                row += 1
                x = Self.padX
            }
            frames.append(CGRect(x: x, y: -CGFloat(row) * rowStride, width: width, height: rowHeight))
            rightEdge = max(rightEdge, x + width)
            x += width + Self.itemGap
        }

        rowCount = row + 1
        let top = Self.padY + CGFloat(row) * rowStride
        topRowY = top
        size = CGSize(width: min(cardMaxWidth, rightEdge + Self.padX),
                      height: top + rowHeight + Self.padY)
        self.frames = frames.map { $0.offsetBy(dx: 0, dy: top) }
        tabOrigin = showsTab ? CGPoint(x: headerTabX, y: top) : nil
    }
}
