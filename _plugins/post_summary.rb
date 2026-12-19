require "nokogiri"

module Jekyll
  module PostSummary
    MAX_LENGTH = 160

    def post_summary(post, length = MAX_LENGTH)
      title = normalize(post["title"])
      explicit = normalize(post["summary"])
      text = if !explicit.empty? && explicit != title
               explicit
             else
               extract_text(post["content"].to_s, title)
             end
      truncate_text(text, length.to_i)
    end

    private

    def extract_text(html, title)
      fragment = Nokogiri::HTML::DocumentFragment.parse(html)
      paragraphs = fragment.css("p").reject do |paragraph|
        paragraph.ancestors.any? { |node| %w[pre table figure].include?(node.name) }
      end
      normal, quoted = paragraphs.partition do |paragraph|
        paragraph.ancestors.none? { |node| node.name == "blockquote" }
      end

      summary = build_summary(normal, title)
      summary.empty? ? build_summary(quoted, title) : summary
    end

    def build_summary(paragraphs, title)
      paragraphs.each_with_object(+"") do |paragraph, summary|
        break summary if summary.length >= MAX_LENGTH

        text = normalize(paragraph.text)
        next if skip_paragraph?(text, title)

        summary << " " unless summary.empty?
        summary << text
      end
    end

    def skip_paragraph?(text, title)
      return true if text.empty? || text == title
      return true if text.match?(/\A#+\S*\z/)
      return true if text.length <= 20 && !text.match?(/[。！？.!?；;：:]$/)

      false
    end

    def normalize(value)
      value.to_s.gsub(/\s+/, " ").strip
    end

    def truncate_text(text, length)
      return text if length <= 0 || text.length <= length

      snippet = text[0, length]
      sentence_end = snippet.rindex(/[。！？!?；;]/)
      if sentence_end && sentence_end >= length * 0.6
        snippet = snippet[0..sentence_end]
      else
        snippet = snippet.sub(/\s+\S*\z/, "")
      end
      "#{snippet.rstrip}…"
    end
  end
end

Liquid::Template.register_filter(Jekyll::PostSummary)
