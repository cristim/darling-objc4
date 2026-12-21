# Incremental refresh regression: a pass revisits a class only when it is new
# or a cache image was mapped since the class was last refreshed.
# Usage: ruby test/darling-relative-refresh-incremental.rb OUTPUT_DIR [CHECKOUT]
# OUTPUT_DIR must exist; the probe binaries are built there and removed after.
require 'open3'
out_dir = ARGV.fetch(0) { abort 'OUTPUT_DIR required (never /tmp)' }
root = ARGV.fetch(1, File.expand_path('..', __dir__))
abort "no such dir #{out_dir}" unless File.directory?(out_dir)
header = File.read(File.join(root, 'runtime/objc-runtime-new.h'))
code = header[/template <typename Class, typename Set>\nstruct relative_refresh_tracker.*?\n};\n/m]
abort 'tracker missing' unless code

# The runtime must clear once per map_images batch (any mh, or a widened cache
# range), never per cache header and never in load_images.
mm = File.read(File.join(root, 'runtime/objc-runtime-new.mm'))
os = File.read(File.join(root, 'runtime/objc-os.mm'))
abort 'map_images must note every batch' unless os.include?('if (mhCount > 0 || relativeRangeChanged) noteRelativeImagesMapped();')
abort 'range change not tracked' unless os =~ /setSharedCacheRange\([^;]*;\s*relativeRangeChanged = true;/m
abort 'load_images must not note' if mm =~ /load_images.*?noteRelativeImagesMapped.*?hasLoadMethods/m
abort 'stats must not use atexit' if mm.include?('atexit(')
abort 'full-pass stats print missing' unless mm =~ /statsEnabled &&\s*\(tracker->fullPasses != fullBefore \|\| tracker->incrementalPasses % 64 == 0\)\)\s*printRelativeRefreshStats\(tracker\)/
abort 'detach_class does not forget' unless mm =~ /relativeRefreshTracker\.get\(true\)->forget\(cls\)/
abort 'fallback does not force a full pass' unless mm =~ /refreshRelativeMetadataListsFromFallback\(\)\s*\{\s*mutex_locker_t lock\(runtimeLock\);\s*relativeRefreshTracker\.get\(true\)->noteImagesMapped\(\);/

def probe(code, out_dir, name, defs = [])
  src = "#{out_dir}/#{name}.cpp"
  File.write(src, <<~CPP)
    #include <assert.h>
    #include <stddef.h>
    #include <stdint.h>
    #include <unordered_set>
    #include <vector>
    #{code}
    typedef int Cls;
    static relative_refresh_tracker<Cls, std::unordered_set<Cls>> t;
    static std::vector<Cls> realized;
    static std::vector<Cls> log;
    static unsigned pass() {  // same shape as refreshRelativeMetadataLists
      log.clear();
      t.beginPass();
      for (Cls c : realized) if (t.shouldRefresh(c)) log.push_back(c);
      return (unsigned)log.size();
    }
    // dlopen of k images: map_images batch (one pass) then load_images per image.
    static void dlopenBatch(unsigned k, bool anyCacheMh, bool rangeChanged) {
      if ((k > 0 && (!ONLY_CACHE || anyCacheMh)) || rangeChanged) t.noteImagesMapped();
      pass();
      for (unsigned i = 0; i < k; i++) {
        if (NOTE_IN_LOAD) t.noteImagesMapped();
        pass();
      }
    }
    int main() {
      realized = {1, 2, 3};
      assert(pass() == 3 && log == (std::vector<Cls>{1, 2, 3}));   // first pass
      assert(pass() == 0);                                         // nothing changed
      assert(pass() == 0);
      realized.insert(realized.begin(), 4);                        // newly realized class
      assert(pass() == 1 && log == (std::vector<Cls>{4}));
      assert(pass() == 0);
      t.noteImagesMapped();                                    // image loaded after realization
      assert(pass() == 4 && log == (std::vector<Cls>{4, 1, 2, 3}));  // same order as a full walk
      assert(pass() == 0);
      t.forget(2); t.forget(3);                                    // disposed, address reused
      assert(pass() == 2 && log == (std::vector<Cls>{2, 3}));
      realized = {4, 1, 2, 3, 5};
      assert(pass() == 1 && log == (std::vector<Cls>{5}));
      realized.push_back(6); t.noteImagesMapped();             // both at once
      assert(pass() == 6 && log == (std::vector<Cls>{4, 1, 2, 3, 5, 6}));
      // dlopen batches: a disk override (non-cache mh) still clears; one full walk per batch.
      t.fullPasses = t.incrementalPasses = 0;
      dlopenBatch(3, true, false);
      assert(t.fullPasses == 1 && t.incrementalPasses == 3);
      t.fullPasses = t.incrementalPasses = 0;
      dlopenBatch(1, false, false);
      assert(t.fullPasses == 1 && t.incrementalPasses == 1);
      t.fullPasses = t.incrementalPasses = 0;
      dlopenBatch(0, false, true);                                 // late cache range widening
      assert(t.fullPasses == 1);
      t.fullPasses = t.incrementalPasses = 0;
      dlopenBatch(0, false, false);                                // nothing mapped
      assert(t.fullPasses == 0 && t.incrementalPasses == 1);
      return 0;
    }
  CPP
  bin = "#{out_dir}/#{name}"
  o, s = Open3.capture2e('clang++', '-std=c++11', *defs, src, '-o', bin)
  abort o unless s.success?
  _, s = Open3.capture2e(bin)
  File.delete(src, bin)
  s.success?
end

REAL = ['-DONLY_CACHE=0', '-DNOTE_IN_LOAD=0']
abort 'real tracker fails the scenarios' unless probe(code, out_dir, 'real', REAL)

mutants = {
  'always skip' => ['return done.insert(cls).second;', 'done.insert(cls); return false;'],
  'ignore late cache image' => ['void noteImagesMapped() { imagesChanged = true; }', 'void noteImagesMapped() {}'],
  'skip on new realizations' => [
    ["bool imagesChanged = false;", "bool imagesChanged = false; bool fresh = false;"],
    ["done.clear();", "done.clear(); fresh = true;"],
    ["++incrementalPasses;", "++incrementalPasses; fresh = false;"],
    ['return done.insert(cls).second;', 'return done.insert(cls).second && fresh;'],
  ],
}
{ 'clear only on cache mh' => ['-DONLY_CACHE=1', '-DNOTE_IN_LOAD=0'],
  'clear in load_images too' => ['-DONLY_CACHE=0', '-DNOTE_IN_LOAD=1'] }.each do |name, defs|
  abort "mutant survived: #{name}" if probe(code, out_dir, 'mutant', defs)
  puts "mutant killed: #{name}"
end
mutants.each do |name, edits|
  edits = [edits] unless edits.first.is_a?(Array)
  m = edits.reduce(code) do |c, (from, to)|
    abort "mutation anchor missing: #{from}" unless c.include?(from)
    c.sub(from, to)
  end
  abort "mutant survived: #{name}" if probe(m, out_dir, 'mutant', REAL)
  puts "mutant killed: #{name}"
end
puts 'PASS: first pass, no-op pass, new class, late cache image, disposal, both'
