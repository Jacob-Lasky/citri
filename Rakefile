LLAMA_SRC = 'deps/llama.cpp'

desc 'Prepare the bundled llama.cpp chat UI for citron --listen'
task :chat_ui do
  abort 'Initialize llama.cpp with git submodule update --init' unless File.file?("#{LLAMA_SRC}/CMakeLists.txt")
  src = File.expand_path(LLAMA_SRC)
  dest = File.expand_path('build/citron-ui')
  mkdir_p dest
  Dir.chdir(src) do
    sh 'cmake', "-DLLAMA_SOURCE_DIR=#{src}", "-DUI_SOURCE_DIR=#{src}/ui/apps/chat",
       "-DUI_BINARY_DIR=#{dest}", '-DHF_BUCKET=ggml-org/llama-ui', '-DHF_ENABLED=ON',
       '-P', "#{src}/scripts/ui-assets.cmake"
  end
  abort 'Chat UI unavailable. Build ui/apps/chat/dist in deps/llama.cpp or retry rake chat_ui.' unless
    [dest, "#{src}/ui/apps/chat"].any? { |dir| File.file?("#{dir}/dist/index.html") }
  # The gem ships the built UI with its license, but no llama.cpp source.
  cp "#{src}/ui/apps/chat/LICENSE", "#{dest}/LICENSE"
end

desc 'Run the Ruby tests'
task :test do
  Dir['test/*_test.rb'].sort.each { |file| ruby file }
end

task default: :chat_ui
