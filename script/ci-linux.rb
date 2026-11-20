#!/usr/bin/env ruby
# Run from the checkout root: ruby script/ci-linux.rb [--strict] [job ...]
# Requires Docker; supports this repository's checkout/run-only Linux workflow.
require 'digest'
require 'fileutils'
require 'json'
require 'open3'
require 'securerandom'
require 'shellwords'
require 'tempfile'
require 'time'
require 'yaml'

class LinuxCI
  class JobSkipped < StandardError; end

  def initialize(root, strict: false)
    @root = root
    @strict = strict
    @config = YAML.safe_load(File.read(File.join(root, '.circleci/config.yml')))
  end

  def run(selected)
    jobs = @config.fetch('workflows').reject { |name, _| name == 'version' }
                  .values.flat_map { |workflow| workflow.fetch('jobs') }.uniq
    raise 'Only plain workflow job names are supported' unless jobs.all? { |job| job.is_a?(String) }
    unknown = selected - jobs
    raise "Unknown jobs: #{unknown.join(', ')}" unless unknown.empty?
    jobs = selected unless selected.empty?
    @images = {}
    @host = nil
    results = jobs.map do |name|
      validate(name)
      run_job(prepare_job(name))
      [name, :passed, nil]
    rescue JobSkipped => e
      [name, :skipped, e.message]
    rescue StandardError => e
      [name, :failed, e.message]
    end
    success = results.none? { |_, status| status == :failed || (@strict && status == :skipped) }
    print_results(results) unless success
    success
  end

  private

  def print_results(results)
    labels = { passed: '✓ PASS', failed: '× FAIL', skipped: '– SKIP' }
    counts = Hash.new(0)
    puts "\nLinux CI results"
    results.each do |name, status, reason|
      counts[status] += 1
      puts "  #{labels.fetch(status)} #{name}"
      reason&.each_line { |line| puts "    #{line}" }
    end
    puts "Jobs: #{counts[:passed]} passed, #{counts[:failed]} failed, #{counts[:skipped]} skipped"
    puts 'Skipped jobs are errors in strict mode.' if @strict && counts[:skipped] > 0
  end

  def validate(name)
    job = @config.fetch('jobs').fetch(name)
    unsupported = job.keys - %w[docker steps shell environment working_directory]
    raise "#{name}: unsupported options: #{unsupported.join(', ')}" unless unsupported.empty?
    images = job.fetch('docker')
    unless images.size == 1 && (images.first.keys - %w[image environment]).empty?
      raise "#{name}: expected one Docker image, without executor options"
    end
    images.first.fetch('image')
    job.fetch('steps').each do |step|
      next if step == 'checkout'
      unless step.is_a?(Hash) && step.keys == ['run']
        raise "#{name}: unsupported step: #{step.inspect}"
      end
      run = step.fetch('run')
      next if run.is_a?(String)
      unless run.is_a?(Hash) && (run.keys - %w[command name shell environment working_directory]).empty?
        raise "#{name}: unsupported run options: #{run.inspect}"
      end
      run.fetch('command')
    end
  end

  def docker(*args)
    raise "Docker command failed: #{['docker', *args].shelljoin}" unless docker_command(*args)
  end

  def docker_command(*args)
    return system('docker', *args) unless @build_log
    Open3.popen2e('docker', *args) do |stdin, output, wait|
      stdin.close
      output.each_line do |line|
        @build_log.write(line)
        @build_diagnostic ||= line.match?(/\b(?:warn(?:ing|ings)?|errors?|fatal|deprecated|deprecation|failed|failure|segmentation fault|core dumped)\b/i)
      end
      wait.value.success?
    end
  end

  def with_build_output(show_diagnostics: true)
    Tempfile.create('carob-ci-build') do |log|
      @build_log = log
      @build_diagnostic = false
      completed = false
      begin
        result = yield log
        completed = true
        result
      rescue JobSkipped
        completed = true
        raise
      ensure
        @build_log = nil
        if !completed || (show_diagnostics && @build_diagnostic)
          log.rewind
          IO.copy_stream(log, $stdout)
        end
      end
    end
  end

  def image_reference(reference)
    return reference if reference.start_with?('sha256:')
    reference = reference.sub(/\A(?:docker.io|index.docker.io|registry-1.docker.io)\//, '').sub(/\Alibrary\//, '')
    reference += ':latest' unless reference.include?('@') || reference.split('/').last.include?(':')
    reference
  end

  def inspect_images(references)
    references = references.uniq
    output, error, status = Open3.capture3('docker', 'image', 'inspect', *references)
    unless status.success? || error.lines.all? { |line| line.match?(/no such (?:image|object)/i) }
      raise "Cannot inspect Docker images: #{error}"
    end
    images = JSON.parse(output)
    by_reference = {}
    images.each do |image|
      [image.fetch('Id'), *image['RepoTags'], *image['RepoDigests']].each do |reference|
        by_reference[image_reference(reference)] = image
      end
    end
    @images ||= {}
    references.each { |reference| @images[reference] = by_reference[image_reference(reference)] }
  end

  def inspect_image(reference)
    inspect_images([reference]) unless @images && @images.key?(reference)
    @images[reference]
  end

  def docker_host
    @host ||= begin
      output, status = Open3.capture2('docker', 'info', '--format', '{{json .}}')
      raise 'Cannot determine Docker host architecture' unless status.success?
      JSON.parse(output)
    end
  end

  def cache_name(reference)
    # Digest references cannot be tags; preserve their identity in a legal tag.
    reference = reference.sub('@sha256:', ':sha256-')
    reference += ':latest' unless reference.split('/').last.include?(':')
    "carob-ci/#{reference}"
  end

  def environment(values)
    (values || {}).flat_map { |key, value| ['--env', "#{key}=#{value}"] }
  end

  def pull_image(reference)
    path = File.join(Dir.home, '.cache/carob-ci/state.json')
    FileUtils.mkdir_p(File.dirname(path))
    # Serialize the read/pull/write cycle so concurrent runners share the cooldown.
    File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
      lock.flock(File::LOCK_EX)
      begin
        state = JSON.parse(File.read(path))
        raise JSON::ParserError, 'expected an object' unless state.is_a?(Hash)
      rescue Errno::ENOENT
        state = {}
      rescue JSON::ParserError => e
        warn "Ignoring invalid pull cache: #{e.message}"
        state = {}
      end
      entry = state[reference]
      last_pull = entry.is_a?(Hash) ? entry['timestamp'] : entry
      age = last_pull.is_a?(Numeric) ? Time.now.to_f - last_pull : nil
      if age && age >= 0 && age <= 12 * 60 * 60
        if entry.is_a?(Hash) && entry['result'] == 'unavailable'
          raise JobSkipped, 'image unavailable for this platform (cached within 12 hours)'
        end
        raise entry.fetch('error') if entry.is_a?(Hash) && entry['result'] == 'error'
        if inspect_image(reference)
          return true
        end
      end
      puts "==> Pulling #{reference}"
      output = +''
      status = Open3.popen2e('docker', 'pull', reference) do |stdin, stream, wait|
        stdin.close
        stream.each_line do |line|
          print line
          output << line
        end
        wait.value
      end
      @images&.delete(reference) if status.success?
      unavailable = !status.success? && output.match?(/no matching manifest for \S+|no match for platform in manifest/i)
      error = "Docker command failed: #{['docker', 'pull', reference].shelljoin}"
      state[reference] = {
        'timestamp' => Time.now.to_f,
        'result' => status.success? ? 'available' : (unavailable ? 'unavailable' : 'error')
      }
      state[reference]['error'] = error unless status.success? || unavailable
      temporary = "#{path}.#{Process.pid}-#{SecureRandom.hex(6)}"
      begin
        File.write(temporary, JSON.pretty_generate(state) + "\n", mode: 'w', perm: 0o600)
        File.rename(temporary, path)
      ensure
        FileUtils.rm_f(temporary)
      end
      raise JobSkipped, 'image unavailable for this platform' if unavailable
      raise error unless status.success?
      true
    end
  end

  def fresh_setup_image?(image, now = Time.now)
    now - Time.iso8601(image.fetch('Created')) <= 30 * 24 * 60 * 60
  rescue KeyError, ArgumentError, TypeError
    false
  end

  def prepare_job(name)
    job = @config.fetch('jobs').fetch(name)
    image = job.fetch('docker').first
    # Use an absolute path: Docker does not expand CircleCI's default ~/project.
    workdir = job.fetch('working_directory', '/root/project').sub(/\A~(?=\/|$)/, '/root')
    reference = image.fetch('image')
    cached_name = cache_name(reference)
    uninspected = [reference, cached_name].reject { |ref| @images.key?(ref) }
    inspect_images(uninspected) unless uninspected.empty?
    pull_image(reference)
    base = inspect_image(reference)
    host = docker_host
    aliases = { 'aarch64' => 'arm64', 'x86_64' => 'amd64', 'armv7l' => 'arm', 'armv6l' => 'arm', 'i386' => '386', 'i686' => '386' }
    host_arch = aliases.fetch(host.fetch('Architecture'), host.fetch('Architecture'))
    unless base.fetch('Architecture') == host_arch && base.fetch('Os') == host.fetch('OSType')
      raise JobSkipped, "image is #{base.fetch('Os')}/#{base.fetch('Architecture')}, Docker host is #{host.fetch('OSType')}/#{host_arch}"
    end
    steps = job.fetch('steps')
    checkout = steps.index('checkout')
    setup = checkout ? steps.take(checkout) : []
    cache_key = Digest::SHA256.hexdigest(JSON.generate([
      1, base.fetch('Id'), setup,
      job['shell'], workdir, image['environment'], job['environment']
    ]))
    cached = inspect_image(cached_name)
    reuse = cached && cached.dig('Config', 'Labels', 'carob-ci.setup-key') == cache_key && fresh_setup_image?(cached)
    prepared = { name: name, workdir: workdir, steps: checkout ? steps.drop(checkout) : steps }
    if reuse
      return prepared.merge(image: cached.fetch('Id'))
    end
    with_build_output(show_diagnostics: false) do |log|
      log.puts "==> Building setup image #{cached_name} (#{name})"
      with_container(name, reference, workdir) do |container|
        run_steps(name, container, workdir, setup)
        docker('commit', '--change', "LABEL carob-ci.setup-key=#{cache_key}", container, cached_name)
        inspect_images([cached_name])
        # Retain IDs: another job may overwrite the same stable cache tag.
        prepared.merge(image: inspect_image(cached_name).fetch('Id'))
      end
    end
  end

  def run_job(prepared)
    name = prepared.fetch(:name)
    puts "==> Running #{name}"
    with_build_output do
      with_container(name, prepared.fetch(:image), prepared.fetch(:workdir)) do |container|
        run_steps(name, container, prepared.fetch(:workdir), prepared.fetch(:steps))
      end
    end
  end

  def with_container(name, reference, workdir)
    job = @config.fetch('jobs').fetch(name)
    image = job.fetch('docker').first
    container = "ci-linux-#{Process.pid}-#{SecureRandom.hex(6)}"
    begin
      # An open stdin keeps sh alive without depending on utilities in old images.
      docker('create', '--name', container, '-i', '--entrypoint', '/bin/sh',
             *environment(image['environment']), *environment(job['environment']),
             reference, '-s')
      started = docker_command('start', container)
      state_json, inspected = Open3.capture2('docker', 'inspect', '--format', '{{json .State}}', container)
      raise "Cannot inspect container #{container}" unless inspected.success?
      state = JSON.parse(state_json)
      unless started && state.fetch('Running')
        logs, = Open3.capture2e('docker', 'logs', container)
        details = [state['Error'], logs].compact.join("\n")
        raise JobSkipped, 'image cannot execute on this platform' if details.match?(/exec format error/i)
        raise "Container failed to start for #{name}: #{details}"
      end
      docker('exec', container, '/bin/sh', '-ec', 'mkdir -p "$1"', 'sh', workdir)
      yield container
    ensure
      docker_command('rm', '--force', container)
    end
  end

  def run_steps(name, container, workdir, steps)
    job = @config.fetch('jobs').fetch(name)
    steps.each do |step|
      if step == 'checkout'
        # docker cp also works with remote daemons; a bind mount would not.
        docker('cp', File.join(@root, '.'), "#{container}:#{workdir}")
        next
      end
      run = step.fetch('run')
      run = { 'command' => run } if run.is_a?(String)
      (@build_log || $stdout).puts "--> #{run.fetch('name', run.fetch('command'))}"
      shell = run['shell'] || job['shell']
      command = if shell
                  [*Shellwords.split(shell), '-ec', run.fetch('command')]
                else
                  # Minimal images may not ship Bash; use it with pipefail when available.
                  ['/bin/sh', '-ec', 'if command -v bash >/dev/null 2>&1; then exec bash -eo pipefail -c "$1"; else exec /bin/sh -ec "$1"; fi',
                   'sh', run.fetch('command')]
                end
      docker('exec', '--workdir', run.fetch('working_directory', workdir),
             *environment(run['environment']), container, *command)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  $stdout.sync = true
  begin
    strict = !!ARGV.delete('--strict')
    exit 1 unless LinuxCI.new(Dir.pwd, strict: strict).run(ARGV)
  rescue StandardError => e
    warn e.message
    exit 1
  rescue Interrupt
    warn 'Interrupted'
    exit 130
  end
end
