import AppKit
import Combine

/// 列表中的单个缩略图 cell。图片加载完成后由 Combine 单独刷新该 cell，
/// 不触发整个 collection view 重新加载。
final class ThumbnailCollectionViewItem: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("ThumbnailCollectionViewItem")

    private var thumbnailCancellable: AnyCancellable?
    private var thumbnailView: ThumbnailCellView { view as! ThumbnailCellView }

    override func loadView() {
        view = ThumbnailCellView(frame: .zero)
    }

    override var isSelected: Bool {
        didSet {
            guard isViewLoaded else { return }
            thumbnailView.setSelected(isSelected)
        }
    }

    func configure(with imageItem: ImageItem) {
        thumbnailCancellable?.cancel()
        thumbnailView.setImage(imageItem.thumbnail)
        thumbnailView.setSelected(isSelected)

        guard imageItem.thumbnailData == nil else { return }
        thumbnailCancellable = imageItem.$thumbnailData
            .sink { [weak self] data in
                self?.thumbnailView.setImage(data.flatMap { NSImage(data: $0) })
            }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnailCancellable?.cancel()
        thumbnailCancellable = nil
        thumbnailView.setImage(nil)
        thumbnailView.setSelected(false)
    }
}

/// AppKit 绘制的缩略图视图：等比填充、圆角裁剪，并用蓝色描边表示选中。
private final class ThumbnailCellView: NSView {
    private let imageView = NSImageView()
    private static let placeholderImage: NSImage? = {
        let configuration = NSImage.SymbolConfiguration(pointSize: 44, weight: .regular)
        return NSImage(systemSymbolName: "photo", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.masksToBounds = true
        layer?.borderWidth = 4
        layer?.borderColor = NSColor.clear.cgColor

        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageAlignment = .alignCenter
        imageView.imageFrameStyle = .none
        imageView.animates = false
        imageView.isEditable = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setImage(_ image: NSImage?) {
        if let image {
            imageView.image = image
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.contentTintColor = nil
        } else {
            imageView.image = Self.placeholderImage
            imageView.imageScaling = .scaleNone
            imageView.contentTintColor = .tertiaryLabelColor
        }
    }

    func setSelected(_ selected: Bool) {
        layer?.borderColor = selected ? NSColor.systemBlue.cgColor : NSColor.clear.cgColor
    }
}
