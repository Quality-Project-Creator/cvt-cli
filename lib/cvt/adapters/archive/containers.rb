# frozen_string_literal: true

# Reference: rubyzip (BSD-2-Clause) https://github.com/rubyzip/rubyzip
# Reference: RubyGems (Ruby License) https://github.com/rubygems/rubygems
# Reference: zlib (zlib license) https://zlib.net

require "fileutils"
require "rubygems/package"
require "tempfile"
require "zlib"
require "zip"

require_relative "../../errors"

module Cvt
  module Adapters
    # Repacks zip/tar/tgz members without extracting to a directory. Entry
    # streams are copied from reader to writer in 64 KiB chunks so archives
    # larger than memory are still handled and the uncompressed budget can be
    # enforced while repacking.
    module Archive
      CONTAINERS = %w[zip tar tgz].freeze
      STREAMS = %w[gz xz bz2].freeze
      DEFAULT_MAX_SIZE = 1024**3
      CHUNK_SIZE = 64 * 1024
      DEFAULT_FILE_MODE = 0o644
      DEFAULT_DIR_MODE = 0o755

      Entry = Struct.new(:name, :mode, :mtime, :size, :directory, :io, keyword_init: true)

      # Hard-linked TAR members carry no payload: their content is the
      # content of the member they point at. The target is looked up in a
      # second handle on the source archive so the payload can be streamed
      # into the output instead of being buffered in memory.
      class TarLinkSource
        def initialize(path, format, target)
          @path = path
          @format = format
          @target = target
          @archive = nil
          @entry = nil
          @size = 0
          @closed = false
        end

        def size
          locate
          @size
        end

        def read(maxlen = nil)
          locate
          return nil unless @entry

          chunk = @entry.read(maxlen)
          close if chunk.nil?
          chunk
        end

        def close
          return if @closed

          @closed = true
          @archive.close if @archive && !@archive.closed?
        end

        private

        def locate
          return if @entry || @closed

          @archive = Archive.open_archive(@path, @format)
          Archive.each_tar_entry(Gem::Package::TarReader.new(@archive)) do |name, header, entry, _link, size|
            next unless name == @target && regular_file?(header)

            @entry = entry
            @size = size
            break
          end
          return if @entry

          close
          raise Cvt::Errors.build(
            "conversion_failed",
            "Unable to resolve hard link target #{@target.inspect}",
            hint: "The archive does not contain the member the hard link points at."
          )
        end

        def regular_file?(header)
          header.typeflag == "0" || header.typeflag == "\0"
        end
      end

      # Gem::Package::TarWriter stamps entries with SOURCE_DATE_EPOCH. This
      # subclass keeps the reader/writer pairing but accepts the source mtime.
      class MtimeTarWriter < Gem::Package::TarWriter
        def add_file_simple(name, mode, size, mtime = nil)
          check_closed

          name, prefix = split_name(name)
          header = Gem::Package::TarHeader.new(
            name: name, mode: mode, size: size, prefix: prefix,
            mtime: (mtime || Gem.source_date_epoch).to_i
          ).to_s
          @io.write header

          stream = Gem::Package::TarWriter::BoundedStream.new(@io, size)
          yield stream if block_given?
          @io.write("\0" * (size - stream.written))
          @io.write("\0" * ((512 - (size % 512)) % 512))

          self
        end

        def mkdir(name, mode, mtime = nil)
          check_closed

          name, prefix = split_name(name)
          @io.write Gem::Package::TarHeader.new(
            name: name, mode: mode, typeflag: "5", size: 0, prefix: prefix,
            mtime: (mtime || Gem.source_date_epoch).to_i
          )

          self
        end
      end

      module_function

      def repack(input, output, from, to, options = {}, warnings = [])
        max_size = max_size(options)
        copied = 0

        with_writer(output, to) do |write|
          each_entry(input, from) do |entry|
            validate_name!(entry.name)
            if entry.directory
              write.call(entry, nil)
            else
              budget = remaining_budget(max_size, copied)
              written = write.call(entry, budget)
              copied += written
              raise max_size_error(max_size) if max_size.positive? && copied > max_size
            end
          end
        end

        warnings << {
          "code" => "archive_metadata_loss",
          "message" => "Entry ownership and extended attributes may not survive repacking " \
                       "from #{from} to #{to}."
        }
        warnings
      end

      def each_entry(path, format, &block)
        case format.to_s
        when "zip"
          Zip::File.open(path) do |zip|
            zip.each do |entry|
              check_zip_entry!(entry)
              if entry.directory?
                block.call(Entry.new(name: entry.name, mode: mode_for(entry), mtime: entry.mtime,
                                     size: 0, directory: true))
              else
                stream = entry.get_input_stream
                begin
                  block.call(Entry.new(name: entry.name, mode: mode_for(entry), mtime: entry.mtime,
                                       size: entry.size, directory: false, io: stream))
                ensure
                  stream.close
                end
              end
            end
          end
        when "tar", "tgz"
          io = open_archive(path, format)
          begin
            read_tar(io, path, format, &block)
          ensure
            io.close
          end
        else
          raise Cvt::Errors.build(
            "unsupported_conversion",
            "native_archive cannot read #{format} as a container",
            hint: "Use zip, tar, or tgz as the container format."
          )
        end
      rescue Cvt::Error
        raise
      rescue Zip::EntryNameError => e
        raise unsafe_error(e.message)
      rescue Zip::Error, Zlib::GzipFile::Error, Gem::Package::TarInvalidError,
             Gem::Package::FormatError, Errno::ENOENT => e
        raise corrupt_error("#{format} archive", e)
      end

      def with_writer(path, format)
        case format.to_s
        when "zip"
          Zip::File.open(path, create: true) do |zip|
            yield lambda { |entry, budget| write_zip(zip, entry, budget) }
          end
        when "tar"
          File.open(path, "wb") do |io|
            tar = MtimeTarWriter.new(io)
            begin
              yield lambda { |entry, budget| write_tar(tar, entry, budget) }
            ensure
              tar.close
            end
          end
        when "tgz"
          Zlib::GzipWriter.open(path) do |gz|
            tar = MtimeTarWriter.new(gz)
            begin
              yield lambda { |entry, budget| write_tar(tar, entry, budget) }
            ensure
              tar.close
            end
          end
        else
          raise Cvt::Errors.build(
            "unsupported_conversion",
            "native_archive cannot write #{format} as a container",
            hint: "Use zip, tar, or tgz as the container format."
          )
        end
      end

      def read_tar(io, path, format, &block)
        each_tar_entry(Gem::Package::TarReader.new(io)) do |name, header, entry, link, size|
          case header.typeflag
          when "5"
            block.call(Entry.new(name: name, mode: header.mode, mtime: time_from(header.mtime),
                                 size: 0, directory: true))
          when "0", "\0"
            block.call(Entry.new(name: name, mode: header.mode, mtime: time_from(header.mtime),
                                 size: size, directory: false, io: entry))
          when "1"
            source = TarLinkSource.new(path, format, link)
            begin
              block.call(Entry.new(name: name, mode: header.mode, mtime: time_from(header.mtime),
                                   size: source.size, directory: false, io: source))
            ensure
              source.close
            end
          else
            raise unsafe_error("non-regular TAR entry #{name.inspect} (type #{header.typeflag.inspect})")
          end
        end
      end

      # Walks TAR members and yields the metadata the member really carries.
      # GNU long names ("L"), GNU long link names ("K"), and PAX extended
      # headers ("x"/"g") hold the member name, link target, and size that
      # the fixed size header fields cannot store.
      def each_tar_entry(tar)
        long_name = nil
        long_link = nil
        file_records = {}
        global_records = {}

        tar.each do |entry|
          header = entry.header
          case header.typeflag
          when "L"
            long_name = tar_text(entry.read)
            next
          when "K"
            long_link = tar_text(entry.read)
            next
          when "x"
            file_records = parse_pax(entry.read)
            next
          when "g"
            global_records = parse_pax(entry.read)
            next
          end

          records = global_records.merge(file_records)
          name = records["path"] || long_name || entry.full_name
          link = records["linkpath"] || long_link || header.linkname
          size = records["size"] ? records["size"].to_i : entry.size
          long_name = nil
          long_link = nil
          file_records = {}
          yield name, header, entry, link, size
        end
      end

      # PAX extended headers store "length key=value" records; the length
      # prefix keeps values that contain newlines in one piece.
      def parse_pax(payload)
        records = {}
        data = payload.to_s
        offset = 0
        while offset < data.length
          space = data.index(" ", offset)
          break unless space

          length = data[offset...space].to_i
          break unless length.positive?

          record = data[offset, length]
          break unless record

          body = record[(space - offset) + 1..].to_s.sub(/\n\z/, "")
          key, _, value = body.partition("=")
          records[key] = value unless key.empty?
          offset += length
        end
        records
      end

      def tar_text(payload)
        payload.to_s.delete("\0").sub(/\n\z/, "")
      end

      def open_archive(path, format)
        return Zlib::GzipReader.open(path) if format.to_s == "tgz"

        File.open(path, "rb")
      end

      def write_zip(zip, entry, budget = nil)
        if entry.directory
          zip.mkdir(entry.name, safe_mode(entry.mode, DEFAULT_DIR_MODE))
          return 0
        end

        bytes = 0
        zip.get_output_stream(entry.name, permissions: safe_mode(entry.mode, DEFAULT_FILE_MODE),
                                              time: entry.mtime || Time.now) do |out|
          bytes = copy_stream(entry.io, out, budget)
        end
        bytes
      end

      def write_tar(tar, entry, budget)
        if entry.directory
          tar.mkdir(entry.name, safe_mode(entry.mode, DEFAULT_DIR_MODE), entry.mtime)
          return 0
        end

        # The member size lives in the TAR header, so the payload is staged
        # first: a source that misreports its size must not produce a member
        # padded with NUL bytes or sized far beyond the copied data.
        written = 0
        Tempfile.create("cvt-tar") do |staged|
          written = copy_stream(entry.io, staged, budget)
          staged.rewind
          tar.add_file_simple(entry.name, safe_mode(entry.mode, DEFAULT_FILE_MODE), written,
                              entry.mtime) do |out|
            copy_stream(staged, out)
          end
        end
        written
      end

      def copy_stream(source, destination, limit = nil)
        written = 0
        while (chunk = source.read(CHUNK_SIZE))
          break if chunk.empty?

          written += chunk.bytesize
          raise max_size_error(limit) if limit && written > limit

          destination.write(chunk)
        end
        written
      end

      def check_zip_entry!(entry)
        if entry.encrypted?
          raise Cvt::Errors.build(
            "conversion_failed",
            "ZIP archive is encrypted",
            hint: "Decrypt the archive first (for example with 7z) and retry; CVT does not accept passwords."
          )
        end
        return if entry.directory? || entry.ftype == :file

        raise unsafe_error("non-regular ZIP entry #{entry.name.inspect} (#{entry.ftype})")
      end

      def validate_name!(name)
        raw = name.to_s
        raise unsafe_error("empty entry name") if raw.empty?

        if raw.start_with?("/", "\\") || raw.match?(/\A[A-Za-z]:/)
          raise unsafe_error("absolute path #{raw.inspect}")
        end
        if raw.split(%r{[/\\]}).include?("..")
          raise unsafe_error("parent-directory reference #{raw.inspect}")
        end
      end

      def unsafe_error(reason)
        Cvt::Errors.build(
          "unsafe_archive",
          "Archive contains an unsafe entry: #{reason}".delete("\n"),
          hint: "Remove absolute paths, '..' references, symlinks, and device files before converting."
        )
      end

      def corrupt_error(label, error)
        Cvt::Errors.build(
          "conversion_failed",
          "Unable to read #{label}: #{error.message.to_s.lines.first.to_s.strip}",
          hint: "Check that the input file is a valid #{label.split.first} archive."
        )
      end

      def max_size_error(_limit = nil)
        Cvt::Errors.build(
          "conversion_failed",
          "Uncompressed archive data exceeds the --max-size limit",
          hint: "Raise --max-size or convert a smaller archive."
        )
      end

      def max_size(options)
        value = options["max_size"]
        return DEFAULT_MAX_SIZE if value.nil? || value.to_s.empty?

        Integer(value)
      rescue ArgumentError, TypeError
        DEFAULT_MAX_SIZE
      end

      def remaining_budget(max_size, copied)
        return nil unless max_size.positive?

        max_size - copied
      end

      def mode_for(entry)
        perms = entry.unix_perms
        perms.to_i & 0o7777
      end

      def safe_mode(mode, fallback)
        value = mode.to_i
        value.zero? ? fallback : value
      end

      def time_from(value)
        return nil if value.nil?

        value.is_a?(Time) ? value : Time.at(Integer(value))
      rescue ArgumentError, TypeError
        nil
      end
    end
  end
end
