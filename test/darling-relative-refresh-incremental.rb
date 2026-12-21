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

# The runtime must feed the tracker from every place the loaded set can grow.
mm = File.read(File.join(root, 'runtime/objc-runtime-new.mm'))
os = File.read(File.join(root, 'runtime/objc-os.mm'))
abort 'load_images does not note cache images' unless mm =~ /noteRelativeCacheImageMapped\(mh\);\s*refreshRelativeMetadataLists\(\);/
abort 'map_images does not note cache images' unless os =~ /noteRelativeCacheImageMapped\(hList\[i\]->mhdr\(\)\);/
abort 'detach_class does not forget' unless mm =~ /relativeRefreshTracker\.get\(true\)->forget\(cls\)/
abort 'fallback does not force a full pass' unless mm =~ /refreshRelativeMetadataListsFromFallback\(\)\s*\{\s*mutex_locker_t lock\(runtimeLock\);\s*relativeRefreshTracker\.get\(true\)->noteCacheImageMapped\(\);/

def probe(code, out_dir, name)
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
    int main() {
      realized = {1, 2, 3};
      assert(pass() == 3 && log == (std::vector<Cls>{1, 2, 3}));   // first pass
      assert(pass() == 0);                                         // nothing changed
      assert(pass() == 0);
      realized.insert(realized.begin(), 4);                        // newly realized class
      assert(pass() == 1 && log == (std::vector<Cls>{4}));
      assert(pass() == 0);
      t.noteCacheImageMapped();                                    // image loaded after realization
      assert(pass() == 4 && log == (std::vector<Cls>{4, 1, 2, 3}));  // same order as a full walk
      assert(pass() == 0);
      t.forget(2); t.forget(3);                                    // disposed, address reused
      assert(pass() == 2 && log == (std::vector<Cls>{2, 3}));
      realized = {4, 1, 2, 3, 5};
      assert(pass() == 1 && log == (std::vector<Cls>{5}));
      realized.push_back(6); t.noteCacheImageMapped();             // both at once
      assert(pass() == 6 && log == (std::vector<Cls>{4, 1, 2, 3, 5, 6}));
      return 0;
    }
  CPP
  bin = "#{out_dir}/#{name}"
  o, s = Open3.capture2e('clang++', '-std=c++11', src, '-o', bin)
  abort o unless s.success?
  _, s = Open3.capture2e(bin)
  File.delete(src, bin)
  s.success?
end

abort 'real tracker fails the scenarios' unless probe(code, out_dir, 'real')

mutants = {
  'always skip' => ['return done.insert(cls).second;', 'done.insert(cls); return false;'],
  'ignore late cache image' => ['void noteCacheImageMapped() { imagesChanged = true; }', 'void noteCacheImageMapped() {}'],
  'skip on new realizations' => [
    ["bool imagesChanged = true;", "bool imagesChanged = true; bool fresh = false;"],
    ["done.clear();", "done.clear(); fresh = true;"],
    ["imagesChanged = false;\n        }", "imagesChanged = false;\n        } else fresh = false;"],
    ['return done.insert(cls).second;', 'return done.insert(cls).second && fresh;'],
  ],
}
mutants.each do |name, edits|
  edits = [edits] unless edits.first.is_a?(Array)
  m = edits.reduce(code) do |c, (from, to)|
    abort "mutation anchor missing: #{from}" unless c.include?(from)
    c.sub(from, to)
  end
  abort "mutant survived: #{name}" if probe(m, out_dir, 'mutant')
  puts "mutant killed: #{name}"
end
puts 'PASS: first pass, no-op pass, new class, late cache image, disposal, both'
